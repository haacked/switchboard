import SwiftUI
import SwitchboardCore

/// The toolbar button that shows or hides a session's side panel. Its parent builds it again on each change.
struct SidePanelToggle: View {
  let fits: Bool
  @Binding var showsPanel: Bool

  var body: some View {
    Toggle(isOn: $showsPanel) {
      Label("Side Panel", systemImage: "sidebar.right")
    }
    .accessibilityLabel(showsPanel ? "Hide Brief, Waits, and Notes" : "Show Brief, Waits, and Notes")
    .disabled(!fits)
    .help(
      "Show or hide the session's brief, waits, schedules, and notes beside the terminals. The panel hides itself, and this button is off, while the view is too narrow for it."
    )
  }
}

/// A session's content with its side panel beside it. The panel hides while the content has no room for it.
struct SidePanelSplit<Content: View>: View {
  let session: SessionSummary
  let showsPanel: Bool
  /// Whether the panel fits now, for the view's `SidePanelToggle`.
  @Binding var fits: Bool
  /// The width that the content needs in a view of the given width.
  let contentMinWidth: (CGFloat) -> CGFloat
  /// The content, which gets its width and whether the panel is beside it.
  @ViewBuilder let content: (_ width: CGFloat, _ besidePanel: Bool) -> Content

  var body: some View {
    GeometryReader { geometry in
      let width = geometry.size.width
      let fits = SidePanel.fits(width: width, beside: contentMinWidth(width))
      let besidePanel = showsPanel && fits
      HStack(spacing: 0) {
        content(besidePanel ? width - SidePanel.width : width, besidePanel)
        if besidePanel {
          Divider()
          SidePanelView(session: session)
        }
      }
      .onChange(of: fits, initial: true) { if self.fits != fits { self.fits = fits } }
    }
  }
}
