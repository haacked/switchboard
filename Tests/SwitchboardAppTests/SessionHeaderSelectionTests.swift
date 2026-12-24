import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A work session in a checkout of PostHog/posthog, so the link line starts with the repo.
private func namedWork() -> SessionSummary {
  var s = notedSession([])
  s.name = "selectable-session-header-text"
  s.repository = "PostHog/posthog"
  return s
}

/// A SwiftUI view in a window that is never shown.
@MainActor
private struct Hosted {
  let host: NSHostingView<AnyView>
  let window: NSWindow

  init(_ view: some View) {
    _ = NSApplication.shared
    host = NSHostingView(rootView: AnyView(view))
    window = NSWindow(
      contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered,
      defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()
  }

  /// Whether the view under a point lets the user select and copy its text. The point is `left` from the view's left
  /// edge and `top` from its top edge. SwiftUI hosts selectable text in a different AppKit view on each macOS
  /// version. On macOS 27 it is a text interaction view, whose right-click menu holds Copy. On macOS 26 it is an
  /// NSTextField. A text field gets its menu from the window's field editor once editing starts. The probe reads
  /// `isSelectable`, which lets the field start a selection.
  func selectsText(left: CGFloat, top: CGFloat) -> Bool {
    let local = NSPoint(x: left, y: host.isFlipped ? top : host.bounds.height - top)
    guard let superview = host.superview, let hit = host.hitTest(host.convert(local, to: superview)) else {
      Issue.record("Nothing in the view at \(local).")
      return false
    }
    if let field = hit as? NSTextField { return field.isSelectable }
    let event = NSEvent.mouseEvent(
      with: .rightMouseDown, location: host.convert(local, to: nil), modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    return event.flatMap { hit.menu(for: $0) }?.items.contains { $0.title == "Copy" } ?? false
  }
}

/// The header's text accepts a drag selection and ⌘C.
@MainActor
@Suite struct SessionHeaderSelectionTests {
  private let header: Hosted = {
    let model = offlineModel()
    return Hosted(
      SessionHeader(session: namedWork(), placement: .inboxCard).environmentObject(model).inlineLinks(model)
        .frame(width: 1024))
  }()

  /// The header's top padding is 8 pt. The title's line is about 20 pt tall.
  @Test func theTitleIsSelectable() {
    #expect(header.selectsText(left: 20, top: 18))
  }

  /// Without a PR, the Inbox header's last line is above its 8 pt bottom padding and starts with the repo.
  @Test func theRepoLabelIsSelectable() {
    #expect(header.selectsText(left: 20, top: header.host.bounds.height - 14))
  }

  /// The probe refuses plain text on the macOS version that runs it.
  @Test func theProbeRefusesPlainText() {
    #expect(!Hosted(Text("plain text").padding(8)).selectsText(left: 20, top: 16))
  }

  /// The probe accepts selectable text on the macOS version that runs it.
  @Test func theProbeAcceptsSelectableText() {
    #expect(Hosted(Text("selectable text").textSelection(.enabled).padding(8)).selectsText(left: 20, top: 16))
  }
}
