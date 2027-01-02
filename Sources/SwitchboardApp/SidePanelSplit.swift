import AppKit
import SwiftTerm
import SwiftUI
import SwitchboardCore

extension EnvironmentValues {
  /// Whether the window is at least `SidePanel.besideWindowWidth` wide.
  @Entry var isWideWindow = false
}

extension SidePanel {
  enum Placement {
    /// In a column of its own, which the view's stored setting shows or hides.
    case beside
    /// Over the trailing part of the content, which keeps its width. The panel starts closed and opens on a click.
    case over
  }

  /// The keys of the settings that show the panel beside the content of a session's own view and of the Inbox.
  static let sessionKey = "sessionSidePanel"
  static let inboxKey = "inboxSidePanel"
  /// The width of the window from which the panel can show beside the content.
  static let besideWindowWidth: CGFloat = 1400
  static let widthOver: CGFloat = 320

  /// Where the panel shows in a view `width` points wide whose content needs `beside` points.
  static func placement(wideWindow: Bool, width: CGFloat, beside: CGFloat) -> Placement {
    wideWindow && fits(width: width, beside: beside) ? .beside : .over
  }
}

extension BoardModel {
  /// Closes the reply, and the panel that is over a session's content, and moves the keyboard focus out of it.
  func closeSidePanel() {
    sidePanelKeys?.returnFocus()
    openSidePanel = nil
    replyPanel = nil
  }
}

/// The button that shows or hides a session's side panel.
struct SidePanelToggle: View {
  @EnvironmentObject var model: BoardModel
  let session: String
  let placement: SidePanel.Placement
  @Binding var showsBeside: Bool

  private var showsReply: Bool { model.replyPanel == session }

  /// While the reply shows, the button closes it and leaves the stored setting alone.
  private var isShown: Binding<Bool> {
    if showsReply { return Binding(get: { true }, set: { if !$0 { model.closeSidePanel() } }) }
    switch placement {
    case .beside: return $showsBeside
    case .over:
      return Binding(
        get: { model.openSidePanel == session },
        set: { if $0 { model.openSidePanel = session } else { model.closeSidePanel() } })
    }
  }

  var body: some View {
    Toggle(isOn: isShown) {
      Label("Side Panel", systemImage: "sidebar.right")
    }
    .accessibilityLabel(
      showsReply ? "Hide Reply" : isShown.wrappedValue ? "Hide Brief, Waits, and Notes" : "Show Brief, Waits, and Notes"
    )
    .help(
      "Show or hide the session's brief, waits, schedules, notes, artifacts, and links. In a narrow window, the panel covers part of the session, and Escape closes it."
    )
    .actionAnchor(.sidePanel)
  }
}

/// A session's content with its side panel, beside it or over it.
struct SidePanelSplit<Content: View>: View {
  @EnvironmentObject var model: BoardModel
  @Environment(\.isWideWindow) private var isWideWindow
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let session: SessionSummary
  let showsBeside: Bool
  /// Where the panel shows now, for the view's `SidePanelToggle`.
  @Binding var placement: SidePanel.Placement
  /// The width that the content needs in a view of the given width.
  let contentMinWidth: (CGFloat) -> CGFloat
  /// Moves the keyboard focus out of the panel when no terminal had it before.
  let focusContent: () -> Void
  /// The least width that the content is laid out in. A narrower view cuts off the content's trailing part, and the
  /// panel over it shows whole.
  var layoutMinWidth: CGFloat = 0
  /// The reply that the panel can show in place of the brief, in the Inbox.
  var reply: ReplyPanel?
  /// The content, which gets its width and whether the panel is beside it.
  @ViewBuilder let content: (_ width: CGFloat, _ besidePanel: Bool) -> Content

  var body: some View {
    let id = session.id
    let shownReply = model.replyPanel == id ? reply : nil
    let isOpen = placement == .over && (model.openSidePanel == id || shownReply != nil)
    let keys = SidePanelKeysView(model: model, session: id, focusContent: focusContent)
    GeometryReader { geometry in
      let width = geometry.size.width
      let contentMinWidth = contentMinWidth(width)
      let placement = SidePanel.placement(wideWindow: isWideWindow, width: width, beside: contentMinWidth)
      let besidePanel = placement == .beside && (showsBeside || shownReply != nil)
      let panelWidth =
        shownReply == nil ? SidePanel.width : ReplyPanelView.besideWidth(width: width, content: contentMinWidth)
      HStack(spacing: 0) {
        content(besidePanel ? width - panelWidth : width, besidePanel)
        if besidePanel {
          // The line is part of the panel's width, which is the room that the placement found beside the content.
          HStack(spacing: 0) {
            Divider().surfaceLine()
            // Escape doesn't close the brief beside the content.
            panel(shownReply, keys: keys, briefKeys: nil)
          }
          .frame(width: panelWidth)
        }
      }
      .onChange(of: placement, initial: true) {
        if self.placement != placement { self.placement = placement }
        // The session still shows, so the keyboard focus moves out of the panel as it does on Escape.
        if model.replyPanel == id {
          model.sidePanelKeys?.returnFocus()
        } else if placement == .beside, model.openSidePanel == id {
          model.closeSidePanel()
        }
      }
    }
    .frame(minWidth: layoutMinWidth)
    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    // The content can grow past this view's width, so the overlay is on the frame.
    .overlay {
      ZStack(alignment: .trailing) {
        if isOpen {
          HStack(spacing: 0) {
            Divider().surfaceLine()
            panel(shownReply, keys: keys, briefKeys: keys)
          }
          .frame(maxWidth: shownReply == nil ? SidePanel.widthOver : ReplyPanelView.widthOver)
          .contentShape(Rectangle())
          // A shadow on the panel itself would also fall from its header onto its content.
          .background { Surface.detail.shadow(color: .black.opacity(0.16), radius: 12, x: -6) }
          .transition(.move(edge: .trailing))
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
      .clipped()
      .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isOpen)
    }
    .onChange(of: reply == nil) { _, gone in if gone, model.replyPanel == id { model.closeSidePanel() } }
    .onDisappear { close() }
  }

  @ViewBuilder
  private func panel(_ reply: ReplyPanel?, keys: SidePanelKeysView, briefKeys: SidePanelKeysView?) -> some View {
    if let reply {
      ReplyPanelView(session: session, panel: reply, keys: keys)
    } else {
      SidePanelView(session: session, keys: briefKeys)
    }
  }

  private func close() {
    if model.openSidePanel == session.id { model.openSidePanel = nil }
    if model.replyPanel == session.id { model.replyPanel = nil }
  }
}

struct SidePanelKeysView: NSViewRepresentable {
  let model: BoardModel
  let session: String
  let focusContent: () -> Void

  func makeNSView(context: Context) -> SidePanelKeys { SidePanelKeys() }

  func updateNSView(_ view: SidePanelKeys, context: Context) {
    view.model = model
    view.session = session
    view.focusContent = focusContent
    model.sidePanelKeys = view
  }
}

/// Closes the side panel that is over the content, or the reply beside it, on Escape, and returns the keyboard focus.
/// It lies in the panel's scrolled content, so its enclosing scroll view holds the panel's fields and none of the
/// content's.
final class SidePanelKeys: NSView {
  weak var model: BoardModel?
  var session = ""
  var focusContent: () -> Void = {}
  /// The terminal that last had the keyboard focus since the panel opened, or as it opened.
  private weak var terminal: TerminalView?
  private var monitor: Any?
  private var focus: NSKeyValueObservation?
  private var isOpen: Bool { model?.openSidePanel == session || model?.replyPanel == session }
  /// The window whose panel the last press of Escape closed. The repeats of that press in that window must not reach
  /// Claude.
  private static weak var closedByLastPress: NSWindow?

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    monitor.map(NSEvent.removeMonitor)
    monitor = nil
    focus = nil
    guard let window else { return }
    focus = window.observe(\.firstResponder, options: [.initial, .new]) { [weak self] window, _ in
      MainActor.assumeIsolated {
        if let terminal = window.firstResponder as? TerminalView { self?.terminal = terminal }
      }
    }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      // Such a pane closes an open diagram first and then calls `closesPanel` itself. Either of the two monitors can
      // see the key before the other.
      if let terminal = event.window?.firstResponder as? TerminalView,
        PaddedTerminalView.containing(terminal)?.monitorsInput == true
      {
        return event
      }
      return SidePanelKeys.closesPanel(event) ? nil : event
    }
  }

  /// Closes the open panel of the event's window when `event` is Escape. Returns true when it
  /// did, and for each repeat of that press in the same window. The terminal can keep the keyboard focus beside an open
  /// panel, so the key would otherwise reach Claude and could interrupt its turn.
  static func closesPanel(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown, event.keyCode == TerminalWake.escapeCode else { return false }
    if event.isARepeat, let closed = closedByLastPress { return event.window === closed }
    closedByLastPress = nil
    guard event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
      let window = event.window, window.attachedSheet == nil,
      (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
      let panel = window.contentView?.firstDescendant(SidePanelKeys.self, where: { $0.isOpen })
    else { return false }
    panel.model?.closeSidePanel()
    closedByLastPress = window
    return true
  }

  /// Moves the keyboard focus from the panel to the terminal that had it before, else to the content.
  func returnFocus() {
    guard let window, let holder = window.firstResponder as? NSView, !(holder is TerminalView),
      let panel = enclosingScrollView, holder.isDescendant(of: panel)
    else { return }
    if let terminal, terminal.window === window {
      window.makeFirstResponder(terminal)
    } else {
      focusContent()
    }
  }
}
