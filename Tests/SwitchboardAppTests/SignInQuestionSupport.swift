import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

extension SignInHosts {
  static let sample = SignInHosts(
    issuer: "id.acme.example", page: "login.umbrella.example", token: "tokens.initech.example",
    registration: "apps.hooli.example")

  /// `sample` with another token host.
  static let changed = SignInHosts(
    issuer: "id.acme.example", page: "login.umbrella.example", token: "tokens.initech.example:8443",
    registration: "apps.hooli.example")
}

extension ApprovedSignIn {
  static let sample = ApprovedSignIn(server: "https://tickets.example.com/mcp", hosts: .sample)
  static let changed = ApprovedSignIn(server: sample.server, hosts: .changed)
}

extension SignInQuestion {
  /// A question of the sample server about `hosts`.
  init(id: UUID, hosts: SignInHosts) {
    self.init(id: id, asked: ApprovedSignIn(server: ApprovedSignIn.sample.server, hosts: hosts))
  }
}

@MainActor
extension [HostedElement] {
  func button(_ label: String) -> HostedElement? { first { $0.role == "AXButton" && $0.label == label } }

  /// Every label and text of the elements, one on each line.
  var text: String {
    flatMap { element -> [String] in
      let hasValue = element.object.responds(to: NSSelectorFromString("accessibilityValue"))
      let value = hasValue ? element.object.value(forKey: "accessibilityValue") as? String : nil
      return [element.label, value ?? ""]
    }
    .filter { !$0.isEmpty }.joined(separator: "\n")
  }

  /// The parts of the question about `asked` that the elements don't show.
  func missingParts(of asked: ApprovedSignIn, name: String) -> [String] {
    let shown = text
    let parts =
      [SignInHosts.title(for: name), SignInHosts.advice, asked.server] + asked.uses.flatMap { [$0.host, $0.purpose] }
    return parts.filter { !shown.contains($0) }
  }
}

/// `SignInQuestionView` at a fixed size, in a window that is never shown.
@MainActor
final class HostedQuestion {
  private(set) var answers: [ApprovedSignIn] = []
  private(set) var cancels = 0
  let window: NSWindow
  private let host = NSHostingView(rootView: AnyView(EmptyView()))
  private let size: CGSize

  init(_ question: SignInQuestion, size: CGSize = CGSize(width: 400, height: 300)) throws {
    HostedView.accessibilityOn
    self.size = size
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    // Without this, the window grows until the whole view fits.
    host.sizingOptions = []
    window.contentView = host
    try show(question)
  }

  func show(_ question: SignInQuestion) throws {
    host.rootView = AnyView(
      SignInQuestionView(
        question: question, name: "Tickets", answer: { self.answers.append($0) }, cancel: { self.cancels += 1 }
      )
      .frame(width: size.width, height: size.height))
    _ = try host.picture()
  }

  var elements: [HostedElement] { HostedView.elements(under: host) }
  var canContinue: Bool { elements.button("Continue")?.isEnabled == true }
  var scroll: NSScrollView? { host.firstDescendant(NSScrollView.self) }

  func press(_ label: String) { elements.button(label)?.press() }

  func waitUntilItCanContinue() async throws {
    await settle { canContinue }
    try #require(canContinue)
  }

  /// A picture of each screen of the text, from its top to its end.
  func screens() async throws -> [Data] {
    guard let scroll, let document = scroll.documentView else { return [try host.picture()] }
    // The scroller fades, so it would make two pictures of the same text differ.
    scroll.hasVerticalScroller = false
    let clip = scroll.contentView
    var screens: [Data] = []
    var top: CGFloat = 0
    repeat {
      clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: top), size: clip.bounds.size)).origin)
      scroll.reflectScrolledClipView(clip)
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(50))
      screens.append(try host.picture())
      top += max(clip.bounds.height - 40, 20)
    } while top + 40 < document.frame.height
    return screens
  }
}

/// Sends the window a press of Return, as AppKit does before a view gets the key.
@MainActor
func pressReturn(in window: NSWindow) throws {
  let event = try #require(NSEvent.key(.keyDown, "\r", code: 36, in: window))
  _ = window.performKeyEquivalent(with: event)
}
