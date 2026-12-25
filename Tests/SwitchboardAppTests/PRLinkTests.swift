import AppKit
import SwiftUI
import SwitchboardCore
import Testing
import os

@testable import SwitchboardApp

/// The URLs that a hosted view passed to the `openURL` environment action.
final class OpenedURLs: Sendable {
  private let opened = OSAllocatedUnfairLock<[URL]>(initialState: [])
  var urls: [URL] { opened.withLock { $0 } }
  func append(_ url: URL) { opened.withLock { $0.append(url) } }
}

/// One accessibility element of a hosted view.
@MainActor
struct HostedElement {
  let role: String
  let label: String
  let object: NSObject

  /// SwiftUI's accessibility nodes do not cast to `NSAccessibilityProtocol`. The call goes through `AnyObject`.
  @discardableResult func press() -> Bool {
    (object as AnyObject).accessibilityPerformPress?() ?? false
  }

  /// VoiceOver's increment action on an adjustable element.
  @discardableResult func increment() -> Bool {
    (object as AnyObject).accessibilityPerformIncrement?() ?? false
  }

  var help: String? { object.value(forKey: "accessibilityHelp") as? String }

  var frame: CGRect? { (object.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue }

  var isEnabled: Bool { object.value(forKey: "accessibilityEnabled") as? Bool == true }
}

/// A SwiftUI view in a window that is never shown, with its accessibility elements.
@MainActor
struct HostedView {
  /// The elements hold no reference to the window. A test keeps the `HostedView` until it has pressed them.
  let window: NSWindow
  let elements: [HostedElement]

  /// SwiftUI builds no accessibility tree until an assistive client asks for one.
  static let accessibilityOn: Void = {
    _ = NSApplication.shared
    // The NSAccessibility protocol has no setter for this attribute. The test
    // sends the deprecated message by its selector instead.
    _ = NSApp.perform(
      NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true, with: "AXEnhancedUserInterface")
  }()

  /// Records an issue when the view exposes no accessibility elements.
  init<V: View>(_ view: V, sourceLocation: SourceLocation = #_sourceLocation) {
    Self.accessibilityOn
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: view)
    window.contentView = host
    host.layoutSubtreeIfNeeded()

    let found = Self.elements(under: host)
    elements = found
    if found.isEmpty {
      Issue.record(
        "The hosted view exposes no accessibility elements. AXEnhancedUserInterface did not build the tree for an unshown window.",
        sourceLocation: sourceLocation)
    }
  }

  static func elements(under root: NSObject) -> [HostedElement] {
    // The rows of a `List` don't answer every key, and a key without an answer raises an exception.
    func value(_ key: String, of object: NSObject) -> Any? {
      object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
    }
    var found: [HostedElement] = []
    func walk(_ object: NSObject) {
      for case let child as NSObject in (value("accessibilityChildren", of: object) as? [Any]) ?? [] {
        found.append(
          HostedElement(
            role: (value("accessibilityRole", of: child) as? String) ?? "",
            label: (value("accessibilityLabel", of: child) as? String) ?? "",
            object: child))
        walk(child)
      }
    }
    walk(root)
    return found
  }

  /// The elements as the view draws them now. `elements` holds the ones from before any press.
  func currentElements() -> [HostedElement] {
    guard let host = window.contentView else { return [] }
    host.layoutSubtreeIfNeeded()
    return Self.elements(under: host)
  }

  var prLinks: [HostedElement] {
    elements.filter { $0.role == "AXLink" && $0.label.hasPrefix("Pull request") }
  }

  /// The static text elements that show `text`. A static text element carries its text as its value, not its label.
  func staticTexts(_ text: String) -> [HostedElement] {
    elements.filter { $0.role == "AXStaticText" && ($0.object.value(forKey: "accessibilityValue") as? String) == text }
  }

  /// The buttons whose label names the session. The card's other buttons (notes, merge, delete) do not name it.
  func buttons(naming name: String) -> [HostedElement] {
    elements.filter { $0.role == "AXButton" && $0.label.contains(name) }
  }
}

private let prNumber = 5
private let httpsURL = "https://github.com/o/r/pull/\(prNumber)"
private let prLabel = "Pull request #\(prNumber)"

/// The PR shapes of a Board card.
enum CardPR: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case https
  case httpsWithCodeOwners
  case notHttps
  case none

  static let linked: [CardPR] = [.https, .httpsWithCodeOwners]
  static let unlinked: [CardPR] = [.notHttps, .none]

  var summary: PRSummary? {
    switch self {
    case .https: return pr(url: httpsURL)
    case .httpsWithCodeOwners:
      var pr = pr(url: httpsURL)
      pr.codeOwners = CodeOwnerStatus(satisfied: false, groups: [])
      return pr
    case .notHttps: return pr(url: "http://github.com/o/r/pull/\(prNumber)")
    case .none: return nil
    }
  }

  private func pr(url: String) -> PRSummary {
    PRSummary(PullRequest(id: "PR_\(prNumber)", number: prNumber, url: url, repo: "o/r"))
  }
}

private let sessionID = "pr-link-session"

private func session(_ pr: CardPR) -> SessionSummary {
  var s = needsItem(sessionID)
  s.pr = pr.summary
  return s
}

@MainActor
private func recording<V: View>(_ view: V, model: BoardModel, into opened: OpenedURLs) -> some View {
  view
    .environmentObject(model)
    .environment(
      \.openURL,
      OpenURLAction {
        opened.append($0)
        return .handled
      })
}

@Suite struct PRLinkLabel {
  @Test func labelNamesThePullRequest() {
    #expect(PRLink.accessibilityLabel("#123") == "Pull request #123")
  }
}

@MainActor
@Suite struct HostedPRLink {
  let url = URL(string: httpsURL)!
  let opened = OpenedURLs()

  @Test func pressOnTheOnlyLinkOpensTheURLOnce() throws {
    let hosted = HostedView(recording(PRLink(text: "#\(prNumber)", url: url), model: offlineModel(), into: opened))
    let links = hosted.elements.filter { $0.role == "AXLink" }
    #expect(links.map(\.label) == [prLabel])

    try #require(links.first).press()

    #expect(opened.urls == [url])
  }
}

/// A button that opens `url` through the `openURL` environment action and reports whether the action accepted it.
private struct OpenURLProbe: View {
  @Environment(\.openURL) private var openURL
  let url: URL
  let completion: (Bool) -> Void

  var body: some View { Button("Open") { openURL(url, completion: completion) } }
}

/// No test presses a link inside a `Text`, because that crashes the test process. The links and the button that the
/// tests press open their URL through the same `openURL` environment action.
@MainActor
@Suite struct HostedOutsideTextLinks {
  @Test(arguments: [
    "https://example.com", "HTTP://example.com", "mailto:a@example.com", "switchboard://session/s1",
    "SWITCHBOARD://session/s1", "switchboard://malformed",
  ])
  func aWebMailOrSessionLinkReachesTheActionAroundTheView(_ link: String) throws {
    let url = try #require(URL(string: link))

    #expect(try opened(pressing: url) == [url])
  }

  @Test(arguments: [
    "file:///Applications/Tool.app", "FILE:///Applications/Tool.app", "smb://example.com/share", "ssh://example.com",
    "x-apple.systempreferences:com.apple.preference.security", "javascript:alert(1)", "docs/setup.md",
    "//example.com/a",
  ])
  func anyOtherLinkOpensNothing(_ link: String) throws {
    #expect(try opened(pressing: #require(URL(string: link))) == [])
  }

  /// A link that goes straight to macOS never reaches the action around the view, so only the completion shows it. The
  /// folder exists because an open that fails also reports false.
  @Test func macOSDoesNotOpenARefusedLink() throws {
    let opened = OpenedURLs()
    var accepted: Bool?
    let probe = OpenURLProbe(url: FileManager.default.temporaryDirectory) { accepted = $0 }
    let hosted = HostedView(recording(probe.outsideTextLinks(), model: offlineModel(), into: opened))

    try #require(hosted.elements.first { $0.role == "AXButton" }).press()

    #expect(accepted == false)
    #expect(opened.urls == [])
  }

  @Test(arguments: [(httpsURL, true), ("file:///Applications/Tool.app", false)])
  func aReportsPullRequestLinkFollowsTheLimit(_ link: String, _ opens: Bool) throws {
    let report = reportFixture("r1")
    var detail = try reportDetailFixture(report, workState: "in_review")
    detail.implementationPRURL = link
    let model = selfDrivingModel([report])
    model.reportDetails[report.id] = .success(detail)
    let opened = OpenedURLs()
    let hosted = HostedView(recording(ReportDetail(report: report), model: model, into: opened))

    try #require(hosted.elements.first { $0.role == "AXLink" && $0.label == "Pull Request" }).press()

    #expect(opened.urls.map(\.absoluteString) == (opens ? [link] : []))
  }

  private func opened(pressing url: URL) throws -> [URL] {
    let opened = OpenedURLs()
    let view = PRLink(text: "#1", url: url).outsideTextLinks()
    let hosted = HostedView(recording(view, model: offlineModel(), into: opened))
    try #require(hosted.prLinks.first).press()
    return opened.urls
  }
}

@MainActor
@Suite struct BoardCardPRLink {
  let model = offlineModel()
  let opened = OpenedURLs()

  func host(_ pr: CardPR, draggable: Bool) -> HostedView {
    let card = BoardCard(session: session(pr))
    return HostedView(
      recording(draggable ? AnyView(card.draggable(sessionID)) : AnyView(card), model: model, into: opened))
  }

  @Test(arguments: CardPR.linked, [false, true])
  func pressOnTheLinkOpensThePRAndLeavesTheModelUnchanged(_ pr: CardPR, draggable: Bool) throws {
    let hosted = host(pr, draggable: draggable)
    #expect(hosted.prLinks.map(\.label) == [prLabel])
    let (selection, inboxFocus, mainView) = (model.selection, model.inboxFocus, model.mainView)

    try #require(hosted.prLinks.first).press()

    #expect(opened.urls == [try #require(pr.summary?.link)])
    #expect(model.selection == selection)
    #expect(model.inboxFocus == inboxFocus)
    #expect(model.mainView == mainView)
  }

  @Test(arguments: CardPR.linked, [false, true])
  func linkCoversThePRNumberOnTheCard(_ pr: CardPR, draggable: Bool) throws {
    let hosted = host(pr, draggable: draggable)
    let link = try #require(hosted.prLinks.first?.frame)
    let card = try #require(hosted.buttons(naming: sessionID).first?.frame)

    #expect(card.contains(link))
    #expect(link.minX > card.midX)
  }

  @Test(arguments: CardPR.unlinked, [false, true])
  func cardWithoutAnHttpsPRExposesNoLink(_ pr: CardPR, draggable: Bool) {
    #expect(host(pr, draggable: draggable).prLinks.isEmpty)
  }

  @Test(arguments: [false, true])
  func cardWithANonHttpsPRShowsTheNumberAsText(draggable: Bool) throws {
    let card = try #require(host(.notHttps, draggable: draggable).buttons(naming: sessionID).first)
    #expect(card.label.contains("#\(prNumber)"))
  }

  @Test(arguments: CardPR.allCases, [false, true])
  func pressOnTheCardSelectsTheSessionAndOpensNoURL(_ pr: CardPR, draggable: Bool) throws {
    let hosted = host(pr, draggable: draggable)
    let cards = hosted.buttons(naming: sessionID)
    #expect(cards.count == 1)

    try #require(cards.first).press()

    #expect(model.selection == sessionID)
    #expect(opened.urls.isEmpty)
  }
}

@MainActor
@Suite struct SessionRowPRLink {
  let opened = OpenedURLs()

  @Test func pressOnTheOnlyLinkOpensThePROnce() throws {
    let hosted = HostedView(
      recording(
        SessionRow(session: session(.https), activeAccount: ClaudeAccount.defaultFolder), model: offlineModel(),
        into: opened))
    #expect(hosted.prLinks.map(\.label) == [prLabel])

    try #require(hosted.prLinks.first).press()

    #expect(opened.urls == [try #require(CardPR.https.summary?.link)])
  }
}
