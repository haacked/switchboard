import AppKit
import WebKit

/// Draws Mermaid diagrams with the bundled mermaid.js in one offscreen web view. The page's content security policy
/// blocks every load, so a diagram's text never leaves the machine. Renders run one at a time, and the results stay
/// cached by source and appearance. A source that Mermaid rejects stays cached as a failure. A timeout or a lost web
/// view is not cached, so a later request renders again.
@MainActor
final class MermaidRenderer: NSObject, WKNavigationDelegate {
  static let shared = MermaidRenderer(script: MermaidRenderer.scriptURL())

  /// Compares sources by their scalars, because Mermaid tells apart spellings that Swift's string equality treats
  /// as the same, such as a precomposed letter and a letter with a combining accent.
  struct Key: Hashable {
    var source: String
    var dark: Bool

    static func == (a: Key, b: Key) -> Bool {
      a.dark == b.dark && a.source.unicodeScalars.elementsEqual(b.source.unicodeScalars)
    }

    func hash(into hasher: inout Hasher) {
      hasher.combine(dark)
      for scalar in source.unicodeScalars { hasher.combine(scalar) }
    }
  }

  /// The image of a finished render, or nil when the render failed.
  private struct Rendered: @unchecked Sendable {
    var image: NSImage?
    /// False when a later render of the same source can succeed, as after a timeout or a lost web view.
    var lasts = true
  }

  private static let maxResults = 64
  /// The largest diagram area in points, about 64 MB of bitmap at twice the scale.
  private static let maxArea = 4_000_000.0
  /// The page size each render starts from. Some diagram types, such as Gantt charts, take their width from it.
  private static let pageSize = NSRect(x: 0, y: 0, width: 800, height: 600)

  private let script: URL?
  private let timeout: Duration
  private var web: WKWebView?
  /// The web view whose page is loading, and the render that waits for the load.
  private var loading: (web: WKWebView, done: CheckedContinuation<Bool, Never>)?
  private var results: [Key: Rendered] = [:]
  private var last: Task<Rendered, Never>?
  private var count = 0

  init(script: URL?, timeout: Duration = .seconds(5)) {
    self.script = script
    self.timeout = timeout
  }

  /// The script `SB_MERMAID_JS` names in a debug build, else the one in the app bundle's resources, else the one in
  /// the source tree that `swift build` and the tests run from. Nil when none exists. A release build ignores
  /// `SB_MERMAID_JS`, because any session can start the installed app with a script of its own.
  nonisolated static func scriptURL(
    environment: [String: String] = ProcessInfo.processInfo.environment, bundle: Bundle = .main
  ) -> URL? {
    let sourceTree = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent("assets/mermaid/mermaid.min.js")
    var candidates: [URL?] = []
    #if DEBUG
      candidates.append(environment["SB_MERMAID_JS"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) })
    #endif
    candidates += [bundle.resourceURL?.appendingPathComponent("Mermaid/mermaid.min.js"), sourceTree]
    return candidates.compactMap { $0 }.first { FileManager.default.fileExists(atPath: $0.path) }
  }

  /// The image of a finished render of `source`. Nil when the render failed or has not finished.
  func cached(_ source: String, dark: Bool) -> NSImage? {
    results[Key(source: source, dark: dark)]?.image
  }

  /// The diagram of `source` in the dark or light theme, or nil when Mermaid cannot draw it.
  func image(_ source: String, dark: Bool) async -> NSImage? {
    let key = Key(source: source, dark: dark)
    if let result = results[key] { return result.image }
    let previous = last
    let task = Task { @MainActor in
      _ = await previous?.value
      // A request for the same diagram that waited behind this one finds its result here.
      if let result = self.results[key] { return result }
      let result = await self.renderWithTimeout(key)
      if result.lasts {
        if self.results.count >= Self.maxResults { self.results.removeAll() }
        self.results[key] = result
      }
      return result
    }
    last = task
    return await task.value.image
  }

  /// A render that does not finish within `timeout` gives nil. The web view is then dropped, so the next render
  /// starts a new one.
  private func renderWithTimeout(_ key: Key) async -> Rendered {
    // A task group would wait for a render that never ends, so the render and the timer race in two tasks.
    await withCheckedContinuation { continuation in
      let race = Race()
      let timer = Task { @MainActor [timeout] in
        try? await Task.sleep(for: timeout)
        guard !Task.isCancelled, race.finish() else { return }
        self.discardWebView()
        continuation.resume(returning: Rendered(image: nil, lasts: false))
      }
      Task { @MainActor in
        let result = await self.render(key)
        guard race.finish() else { return }
        timer.cancel()
        continuation.resume(returning: result)
      }
    }
  }

  /// Whether a race has a winner. Only the first `finish` returns true.
  @MainActor private final class Race {
    private var finished = false

    func finish() -> Bool {
      defer { finished = true }
      return !finished
    }
  }

  private func render(_ key: Key) async -> Rendered {
    guard let web = await webView() else { return Rendered(image: nil, lasts: script == nil) }
    web.frame = Self.pageSize
    count += 1
    // Mermaid draws a warning in place of a source over its text limit, so the limit is off. The area limit and the
    // timeout bound the cost of a large diagram instead.
    let size: Any?
    do {
      size = try await web.callAsyncJavaScript(
        """
        mermaid.initialize({
          startOnLoad: false, securityLevel: 'strict', theme: dark ? 'dark' : 'default',
          maxTextSize: Number.MAX_SAFE_INTEGER,
        });
        const out = document.getElementById('out');
        out.innerHTML = '';
        const {svg} = await mermaid.render(id, source);
        out.innerHTML = svg;
        const element = out.querySelector('svg');
        const box = element.viewBox.baseVal;
        const size = box && box.width > 0 ? box : element.getBoundingClientRect();
        element.setAttribute('width', size.width);
        element.setAttribute('height', size.height);
        element.style.maxWidth = 'none';
        return [Math.ceil(size.width), Math.ceil(size.height)];
        """,
        arguments: ["source": key.source, "dark": key.dark, "id": "diagram\(count)"], contentWorld: .page)
    } catch let error as WKError where error.code == .javaScriptExceptionOccurred {
      return Rendered(image: nil)
    } catch {
      return Rendered(image: nil, lasts: false)
    }
    // The snapshot bitmap of a larger diagram would take hundreds of megabytes, so it shows its source instead.
    guard let size = size as? [Double], size.count == 2, size.allSatisfy({ $0 > 0 }), size[0] * size[1] <= Self.maxArea
    else {
      return Rendered(image: nil)
    }
    // A render that timed out finishes on a web view that the renderer dropped.
    guard web === self.web else { return Rendered(image: nil, lasts: false) }
    web.frame = NSRect(x: 0, y: 0, width: size[0], height: size[1])
    guard let image = try? await web.takeSnapshot(configuration: nil) else { return Rendered(image: nil, lasts: false) }
    return Rendered(image: image)
  }

  /// The web view with mermaid.js loaded, made on first use. A web view that the renderer dropped after a timeout
  /// stays in memory until its script returns, because a script cannot be stopped. Nil when the script is missing or the page fails to load.
  private func webView() async -> WKWebView? {
    if let web { return web }
    guard let script, let scriptText = try? String(contentsOf: script, encoding: .utf8) else { return nil }
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.userContentController.addUserScript(
      WKUserScript(source: scriptText, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
    web.setValue(false, forKey: "drawsBackground")
    web.navigationDelegate = self
    let ok = await withCheckedContinuation { continuation in
      loading = (web, continuation)
      web.loadHTMLString(Self.page, baseURL: nil)
    }
    guard ok else { return nil }
    self.web = web
    return web
  }

  private func discardWebView() {
    web?.navigationDelegate = nil
    web = nil
    finishLoading(loading?.web, ok: false)
  }

  private func finishLoading(_ webView: WKWebView?, ok: Bool) {
    guard let loading, loading.web === webView else { return }
    loading.web.navigationDelegate = ok ? self : nil
    self.loading = nil
    loading.done.resume(returning: ok)
  }

  private static let page = """
    <!doctype html><html><head>
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:">
    </head><body style="margin:0;background:transparent"><div id="out"></div></body></html>
    """

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    finishLoading(webView, ok: true)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    finishLoading(webView, ok: false)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    finishLoading(webView, ok: false)
  }

  /// Blocks every navigation after the first page, such as a link in a label.
  func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    decisionHandler(navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    if webView === web { discardWebView() } else { finishLoading(webView, ok: false) }
  }
}
