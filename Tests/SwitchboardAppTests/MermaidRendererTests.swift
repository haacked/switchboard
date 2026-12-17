import AppKit
import Foundation
import SwiftUI
import SwitchboardCore
import Testing
import WebKit

@testable import SwitchboardApp

/// An object that answers WebKit's private `_webProcessIdentifier` key with a pid that the test picks.
private final class FakeWebView: NSObject {
  @objc let _webProcessIdentifier: pid_t

  init(_ pid: pid_t) {
    _webProcessIdentifier = pid
    super.init()
  }
}

private final class PlainSwiftObject {}

/// Whether `pid` names a live WebContent process. The name check keeps a reused pid from reading as the old process.
private func webContentRuns(_ pid: pid_t) -> Bool {
  guard kill(pid, 0) == 0, let path = ProcessTable.programPath(of: pid) else { return false }
  return (path as NSString).lastPathComponent == "com.apple.WebKit.WebContent"
}

/// A diagram view in a window that is never shown. Each change lays the view out and draws it once, so its task
/// starts.
@MainActor private final class ShownDiagram {
  private let pasteboard: NSPasteboard.Name?
  private let host: NSHostingView<AnyView>
  private let window: NSWindow

  /// The view's copy button writes to `pasteboard`. Without one, `copySource` refuses, so a test never writes to the
  /// general pasteboard.
  init(_ view: MermaidDiagramView, colorScheme: ColorScheme = .light, pasteboard: NSPasteboard.Name? = nil) {
    self.pasteboard = pasteboard
    _ = NSApplication.shared
    // SwiftUI builds no accessibility tree until an assistive client asks for one.
    _ = NSApp.perform(
      NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
    host = NSHostingView(rootView: AnyView(EmptyView()))
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    show(view, colorScheme: colorScheme)
  }

  func show(_ view: MermaidDiagramView, colorScheme: ColorScheme = .light) {
    host.rootView = AnyView(
      view.environment(\.colorScheme, colorScheme).environment(\.copyPasteboard, pasteboard ?? .general))
    draw()
  }

  /// The accessibility elements of the view, with their role, label, and value.
  var elements: [(role: String, label: String, value: String?, object: NSObject)] {
    var found: [(role: String, label: String, value: String?, object: NSObject)] = []
    func walk(_ object: NSObject) {
      for case let child as NSObject in (object.value(forKey: "accessibilityChildren") as? [Any]) ?? [] {
        found.append(
          (
            (child.value(forKey: "accessibilityRole") as? String) ?? "",
            (child.value(forKey: "accessibilityLabel") as? String) ?? "",
            child.value(forKey: "accessibilityValue") as? String, child
          ))
        walk(child)
      }
    }
    walk(host)
    return found
  }

  /// Presses the button that copies the diagram's source.
  func copySource() -> Bool {
    guard pasteboard != nil,
      let button = elements.first(where: { $0.role == "AXButton" && $0.label == "Copy diagram source" })
    else {
      return false
    }
    return (button.object as AnyObject).accessibilityPerformPress?() ?? false
  }

  private func draw() {
    host.layoutSubtreeIfNeeded()
    if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
      host.cacheDisplay(in: host.bounds, to: bitmap)
    }
  }
}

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

  /// A fake `render` that draws an SVG 10 points wide for each UTF-16 unit of the source, so a decomposed spelling
  /// draws wider than its precomposed one.
  private static let widthScript = """
    window.mermaid = { initialize() {}, render(id, source) {
      const width = source.length * 10;
      const rect = `<rect width='${width}' height='10'/>`;
      return Promise.resolve({svg: `<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 ${width} 10'>${rect}</svg>`});
    } };
    """

  /// The timeout leaves room for a cold start on a loaded machine. It stays under the 30 second deadline that
  /// `Rendering` gives a result.
  private func renderer(timeout: Duration = .seconds(20), blocksLoads: Bool = true) throws -> MermaidRenderer {
    let script: URL = try #require(MermaidRenderer.scriptURL(environment: [:]))
    return MermaidRenderer(script: script, timeout: timeout, blocksLoads: blocksLoads)
  }

  /// Writes `text` as mermaid.min.js in a new temp folder. The caller removes the folder.
  private func fakeScript(_ text: String) throws -> URL {
    let script = try temp().appendingPathComponent("mermaid.min.js")
    try Data(text.utf8).write(to: script)
    return script
  }

  /// The first non-nil `value` within `limit`, or nil.
  private func eventually<T>(within limit: Duration = .seconds(30), _ value: () -> T?) async -> T? {
    let end = ContinuousClock.now + limit
    repeat {
      if let found = value() { return found }
      try? await Task.sleep(for: .milliseconds(50))
    } while ContinuousClock.now < end
    return value()
  }

  private func holds(within limit: Duration, _ condition: () -> Bool) async -> Bool {
    await eventually(within: limit) { condition() ? true : nil } ?? false
  }

  /// The pid that `read` gives once two reads 200 ms apart agree, or nil when that takes longer than `limit`.
  /// WebKit can move a loading view to another process when its navigation commits.
  private func steadyProcess(within limit: Duration, _ read: () -> pid_t?) async -> pid_t? {
    let end = ContinuousClock.now + limit
    var last: pid_t?
    while ContinuousClock.now < end {
      let pid = read()
      if let pid, pid == last { return pid }
      last = pid
      try? await Task.sleep(for: .milliseconds(200))
    }
    return nil
  }

  /// The steady pid of the renderer's live web view. The 8 s deadline stays below the 10 s timeout of the hang
  /// tests' renderers, because `activeWebView` is nil after a timeout.
  private func steadyProcess(of renderer: MermaidRenderer) async -> pid_t? {
    await steadyProcess(within: .seconds(8)) {
      renderer.activeWebView.flatMap { MermaidRenderer.webContentProcess(of: $0) }
    }
  }

  /// A web view with its own data store, as the renderer makes, and the pid of its page's process.
  private func loadedWebView() async throws -> (web: WKWebView, pid: pid_t) {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100), configuration: configuration)
    web.loadHTMLString("<p>page</p>", baseURL: nil)
    let pid = try #require(await steadyProcess(within: .seconds(20)) { MermaidRenderer.webContentProcess(of: web) })
    return (web, pid)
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

  #if DEBUG
    @Test func theEnvironmentOverridesTheScript() throws {
      let folder = try temp()
      defer { try? FileManager.default.removeItem(at: folder) }
      let script = folder.appendingPathComponent("mermaid.min.js")
      try Data("/* test */".utf8).write(to: script)

      let found = MermaidRenderer.scriptURL(environment: ["SB_MERMAID_JS": script.path])

      #expect(found?.resolvingSymlinksInPath().path == script.resolvingSymlinksInPath().path)
    }
  #endif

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
    let bundle = try #require(Bundle(url: app))

    let fromBundle = MermaidRenderer.scriptURL(environment: [:], bundle: bundle)

    #expect(fromBundle?.resolvingSymlinksInPath().path == bundled.resolvingSymlinksInPath().path)
    #if DEBUG
      let override = folder.appendingPathComponent("override.js")
      try Data("/* override */".utf8).write(to: override)

      let fromOverride = MermaidRenderer.scriptURL(environment: ["SB_MERMAID_JS": override.path], bundle: bundle)

      #expect(fromOverride?.resolvingSymlinksInPath().path == override.resolvingSymlinksInPath().path)
    #endif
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
  /// of them, so the diagram's text never leaves the machine. A renderer without the policy then renders the same
  /// source, and its connection shows that the source does reach the network. That render hangs because the
  /// listener sends no data. The test never waits for it. The `<img>` label source draws once its load fails.
  /// Mermaid sizes an image shape from the loaded image, so that source ends without an image.
  @Test(arguments: [
    ("flowchart LR\n  A@{ img: \"http://127.0.0.1:PORT/a.png\", label: \"A\", pos: \"t\", w: 60, h: 60 }", false),
    ("flowchart LR\n  A[\"<img src='http://127.0.0.1:PORT/a.png'>\"] --> B", true),
  ])
  func aRenderLoadsNothingFromTheNetwork(template: String, draws: Bool) async throws {
    let listener = try LoopbackListener()
    let source = template.replacingOccurrences(of: "PORT", with: "\(listener.port)")
    let blocking = try renderer()
    let open = try renderer(blocksLoads: false)

    let drawn = await draw(source, with: blocking)

    if draws {
      #expect(drawn.image != nil)
    } else {
      #expect(drawn.endedWithoutAnImage)
    }
    #expect(await !listener.connects(within: .seconds(1)))
    _ = Rendering { await open.image(source, dark: false) }
    #expect(
      await listener.connects(within: .seconds(20)), "the source should reach the listener without the policy")
  }

  @Test func theSharedRendererBlocksLoads() {
    #expect(MermaidRenderer.shared.blocksLoads)
  }

  @Test func aRendererBlocksLoadsUnlessToldNotTo() {
    #expect(MermaidRenderer(script: nil).blocksLoads)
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

  // MARK: - The diagram view

  /// Swift's string equality treats the two spellings as the same, so SwiftUI keeps the old view unless the view
  /// compares its source by scalars. `cached` reads by scalars, so the decomposed image is the one the view asked for.
  @Test func aShownDiagramRedrawsWhenOnlyItsSourcesCompositionChanges() async throws {
    let script = try fakeScript(Self.widthScript)
    defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
    let renderer = MermaidRenderer(script: script, timeout: .seconds(20))
    let shown = ShownDiagram(MermaidDiagramView(source: "\u{C9}", renderer: renderer))
    let composed = try #require(await eventually { renderer.cached("\u{C9}", dark: false) })

    shown.show(MermaidDiagramView(source: "E\u{301}", renderer: renderer))

    let decomposed = try #require(await eventually { renderer.cached("E\u{301}", dark: false) })
    #expect(decomposed.size.width > composed.size.width)
    withExtendedLifetime(shown) {}
  }

  /// A renderer without a script draws nothing, so the view keeps showing its source as a code block beside the copy
  /// button. Each child must take the new source, also when the new source differs only in composition.
  @Test(arguments: [("\u{C9}", "E\u{301}"), ("graph TD", "graph LR")])
  func aShownDiagramsChildrenTakeItsNewSource(old: String, new: String) async throws {
    let renderer = MermaidRenderer(script: nil)
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("mermaid-test-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    let shown = ShownDiagram(MermaidDiagramView(source: old, renderer: renderer), pasteboard: pasteboard.name)

    shown.show(MermaidDiagramView(source: new, renderer: renderer))

    #expect(shown.copySource())
    let copied = try #require(pasteboard.string(forType: .string))
    #expect(MermaidRenderer.sameScalars(copied, new))
    #expect(shown.elements.contains { $0.value.map { MermaidRenderer.sameScalars($0, new) } ?? false })
    withExtendedLifetime(shown) {}
  }

  @Test func aShownDiagramRedrawsWhenTheColorSchemeChanges() async throws {
    let script = try fakeScript(Self.widthScript)
    defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
    let renderer = MermaidRenderer(script: script, timeout: .seconds(20))
    let view = MermaidDiagramView(source: "graph TD", renderer: renderer)
    let shown = ShownDiagram(view, colorScheme: .light)
    _ = try #require(await eventually { renderer.cached("graph TD", dark: false) })

    shown.show(view, colorScheme: .dark)

    #expect(await eventually { renderer.cached("graph TD", dark: true) } != nil)
    withExtendedLifetime(shown) {}
  }

  @Test func aShownDiagramRedrawsWithANewRenderer() async throws {
    let script = try fakeScript(Self.widthScript)
    defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
    let first = MermaidRenderer(script: script, timeout: .seconds(20))
    let second = MermaidRenderer(script: script, timeout: .seconds(20))
    let shown = ShownDiagram(MermaidDiagramView(source: "graph TD", renderer: first))
    _ = try #require(await eventually { first.cached("graph TD", dark: false) })

    shown.show(MermaidDiagramView(source: "graph TD", renderer: second))

    #expect(await eventually { second.cached("graph TD", dark: false) } != nil)
    withExtendedLifetime(shown) {}
  }

  /// The view's equality decides whether SwiftUI runs `body` again, and the key's equality decides which render the
  /// task asks for and which cached image it reads. Each pair that Swift's string equality treats as the same has
  /// different scalars: a precomposed letter and a decomposed one, the Angstrom sign and the letter Å, and two
  /// orders of the same combining marks.
  @Test(arguments: [
    ("\u{C9}", "E\u{301}"),
    ("\u{C5}", "\u{212B}"),
    ("q\u{307}\u{323}", "q\u{323}\u{307}"),
    ("", ""),
    ("graph TD\n  A --> B", "graph TD\n  A --> B"),
    ("graph TD", "graph LR"),
    ("", " "),
    ("\r\n", "\n"),
  ])
  func theViewAndTheCacheKeyAgreeOnWhetherTwoSourcesMatch(a: String, b: String) {
    let renderer = MermaidRenderer(script: nil)

    let views = MermaidDiagramView(source: a, renderer: renderer) == MermaidDiagramView(source: b, renderer: renderer)
    let keys = MermaidRenderer.Key(source: a, dark: false) == MermaidRenderer.Key(source: b, dark: false)

    #expect(views == keys)
  }

  @Test func viewsOfSourcesThatDifferOnlyInCompositionAreNotEqual() {
    let renderer = MermaidRenderer(script: nil)

    #expect(
      MermaidDiagramView(source: "\u{C9}", renderer: renderer)
        != MermaidDiagramView(source: "E\u{301}", renderer: renderer))
  }

  @Test func viewsWithDifferentRenderersAreNotEqual() {
    let source = "graph TD"

    #expect(
      MermaidDiagramView(source: source, renderer: MermaidRenderer(script: nil))
        != MermaidDiagramView(source: source, renderer: MermaidRenderer(script: nil)))
  }

  // MARK: - Ending a timed-out render's process

  /// One fake script loops in `render`. The other loops at the top level, so the page never finishes loading. Nothing
  /// but SIGKILL stops the script, so the renderer must end the dropped web view's process. If it does not, the test
  /// ends the process itself. A promise that never settles leaves no script running, because WebKit fails the call
  /// once the promise becomes unreachable.
  @Test(arguments: [
    "window.mermaid = { initialize() {}, render() { while (true) {} } };",
    "while (true) {}",
  ])
  func aRenderThatTimesOutEndsItsWebContentProcess(script text: String) async throws {
    let script = try fakeScript(text)
    defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
    let renderer = MermaidRenderer(script: script, timeout: .seconds(10))
    let rendering = Rendering { await renderer.image(MermaidFixtures.storage, dark: false) }
    let pid = try #require(await steadyProcess(of: renderer))
    defer { if webContentRuns(pid) { kill(pid, SIGKILL) } }
    try #require(webContentRuns(pid))

    let result = await rendering.result()

    #expect(result.endedWithoutAnImage)
    #expect(renderer.lastKilledProcess == pid)
    #expect(await holds(within: .seconds(5)) { !webContentRuns(pid) })
  }

  /// Renderer A's kill must reach only the process of the web view that A dropped. A kill of B's process would drop
  /// B's web view, and B's next draw would then run in a new process. So the test checks that B's view keeps its pid
  /// after the second draw.
  @Test func aTimeoutInOneRendererLeavesAnotherRenderersProcessRunning() async throws {
    let drawing = try fakeScript(Self.widthScript)
    defer { try? FileManager.default.removeItem(at: drawing.deletingLastPathComponent()) }
    let hanging = try fakeScript("window.mermaid = { initialize() {}, render() { while (true) {} } };")
    defer { try? FileManager.default.removeItem(at: hanging.deletingLastPathComponent()) }
    let b = MermaidRenderer(script: drawing, timeout: .seconds(20))
    _ = try #require(await draw("graph TD", with: b).image)
    let bProcess = try #require(await steadyProcess(of: b))
    let a = MermaidRenderer(script: hanging, timeout: .seconds(10))
    let aRendering = Rendering { await a.image("graph TD", dark: false) }
    let aProcess = try #require(await steadyProcess(of: a))
    defer { if webContentRuns(aProcess) { kill(aProcess, SIGKILL) } }

    let hung = await aRendering.result()

    try #require(hung.endedWithoutAnImage)
    #expect(a.lastKilledProcess == aProcess)
    #expect(await draw("graph LR", with: b).image != nil)
    #expect(await steadyProcess(of: b) == bProcess)
    #expect(webContentRuns(bProcess))
  }

  /// Pid 0 and a negative pid signal the app's process group or every process the user owns. `getpid()` is the app.
  @Test(arguments: [0, -1, -getpid(), getpid()])
  func aPidThatWouldSignalTheAppIsRefused(pid: pid_t) {
    // The lookup names every pid WebContent, so only the pid checks can refuse.
    let everyPidIsWebContent: (pid_t) -> String? = { _ in
      "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent"
    }
    #expect(MermaidRenderer.isWebContentProcess(getpid() &+ 1, programPath: everyPidIsWebContent))
    #expect(!MermaidRenderer.isWebContentProcess(pid, programPath: everyPidIsWebContent))
    #expect(!MermaidRenderer.isWebContentProcess(pid))
    #expect(!MermaidRenderer.mayKill(pid, others: []))
  }

  @Test func aLiveProcessThatIsNotWebContentIsRefusedAndSurvives() throws {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["60"]
    try child.run()
    defer {
      child.terminate()
      child.waitUntilExit()
    }

    let isWebContent = MermaidRenderer.isWebContentProcess(child.processIdentifier)
    let allowed = MermaidRenderer.mayKill(child.processIdentifier, others: [])

    #expect(!isWebContent)
    #expect(!allowed)
    #expect(child.isRunning)
  }

  @Test func aPidWithNoProcessIsRefused() throws {
    let done = Process()
    done.executableURL = URL(fileURLWithPath: "/usr/bin/true")
    try done.run()
    done.waitUntilExit()

    #expect(!MermaidRenderer.isWebContentProcess(done.processIdentifier))
    #expect(!MermaidRenderer.mayKill(done.processIdentifier, others: []))
  }

  @Test func aPidThatAnotherLiveWebViewReportsIsRefused() async throws {
    let loaded = try await loadedWebView()

    #expect(!MermaidRenderer.mayKill(loaded.pid, others: [FakeWebView(loaded.pid)]))
    withExtendedLifetime(loaded.web) {}
  }

  /// The control for the refusal above: the same live WebContent pid may be killed when no other view reports it.
  @Test func aPidThatNoOtherWebViewReportsMayBeKilled() async throws {
    let loaded = try await loadedWebView()

    #expect(MermaidRenderer.mayKill(loaded.pid, others: [FakeWebView(loaded.pid &+ 1), NSObject()]))
    withExtendedLifetime(loaded.web) {}
  }

  @Test func theReaderGivesTheObjectsWebProcessIdentifier() {
    #expect(MermaidRenderer.webContentProcess(of: FakeWebView(4321)) == 4321)
  }

  /// A web view whose process has died reads 0.
  @Test(arguments: [0, -1] as [pid_t])
  func aWebProcessIdentifierOfZeroOrLessReadsAsNoProcess(pid: pid_t) {
    #expect(MermaidRenderer.webContentProcess(of: FakeWebView(pid)) == nil)
  }

  /// Reading a key that the object lacks would raise an Objective-C exception, which Swift cannot catch.
  @Test func anObjectWithoutAWebProcessIdentifierReadsAsNoProcess() {
    #expect(MermaidRenderer.webContentProcess(of: NSObject()) == nil)
    #expect(MermaidRenderer.webContentProcess(of: PlainSwiftObject()) == nil)
  }
}
