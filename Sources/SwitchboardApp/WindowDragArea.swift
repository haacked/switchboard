import AppKit
import SwiftUI

extension View {
  /// Makes the empty parts of the view act as the window's title bar: a drag moves the window, and a double click does
  /// what the user chose in System Settings. Put it before an opaque background, which would cover the area.
  func dragsWindow() -> some View { background { WindowDragArea() } }
}

/// `WindowDragGesture` needs macOS 15, so this is an AppKit view. In the top 32 points of the window, macOS does the same
/// by itself and sends the view nothing.
private struct WindowDragArea: NSViewRepresentable {
  func makeNSView(context: Context) -> WindowDragView { WindowDragView() }
  func updateNSView(_ view: WindowDragView, context: Context) {}
}

final class WindowDragView: NSView {
  /// What a double click on a title bar does. System Settings ▸ Desktop & Dock stores it under `defaultsKey`.
  enum DoubleClick: Equatable {
    case zoom, minimize, nothing

    static let defaultsKey = "AppleActionOnDoubleClick"

    /// The setting is missing until the user changes it. Its default zooms. Fill zooms too, because
    /// AppKit has no public call that fills.
    init(setting: String?) {
      switch setting {
      case "Minimize": self = .minimize
      case "None": self = .nothing
      default: self = .zoom
      }
    }
  }

  #if DEBUG
    /// What the last press did, for ShellSelfTest. It posts events to a hidden window, which they can't drag.
    static var lastPress: String?
  #endif

  /// A title bar drags a window that is not key.
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func mouseDown(with event: NSEvent) {
    guard let window else { return }
    #if DEBUG
      Self.lastPress = event.clickCount == 2 ? "double click" : "drag"
    #endif
    guard event.clickCount == 2 else { return window.performDrag(with: event) }
    switch DoubleClick(setting: UserDefaults.standard.string(forKey: DoubleClick.defaultsKey)) {
    case .zoom: window.performZoom(nil)
    case .minimize: window.performMiniaturize(nil)
    case .nothing: break
    }
  }
}
