import AppKit

/// Keeps `BoardModel.mainWindowHasSheet` true while the main window has a sheet, including one that a view presents
/// from its own state. A confirmation dialog and an alert are sheets too.
@MainActor
enum MainWindowSheet {
  private static var observers: [any NSObjectProtocol] = []

  static func install(_ model: BoardModel) {
    guard observers.isEmpty else { return }
    observers = observe(model)
  }

  static func observe(_ model: BoardModel, center: NotificationCenter = .default) -> [any NSObjectProtocol] {
    // The end is matched by identity, so the end of a sheet on another window or on a sheet never clears the flag.
    weak var parent: NSWindow?
    // AppKit can post these during a SwiftUI view update, when a published value must not change.
    func publish(_ hasSheet: Bool) {
      DispatchQueue.main.async { model.mainWindowHasSheet = hasSheet }
    }
    return [
      center.addObserver(forName: NSWindow.willBeginSheetNotification, object: nil, queue: nil) { note in
        let window = note.object as? NSWindow
        MainActor.assumeIsolated {
          guard let window, window.title == NSWindow.switchboardTitle, window.sheetParent == nil else { return }
          parent = window
          publish(true)
        }
      },
      center.addObserver(forName: NSWindow.didEndSheetNotification, object: nil, queue: nil) { note in
        let window = note.object as? NSWindow
        MainActor.assumeIsolated {
          guard let window, window === parent else { return }
          publish(false)
        }
      },
    ]
  }
}

extension NSWindow {
  static let switchboardTitle = "Switchboard"
}

extension BoardModel {
  /// Whether the main window has a sheet, or the model is about to present one. A sheet does not block the menu bar,
  /// so a command that would replace the view under a sheet checks this. `presentingSheet` turns false as soon as the
  /// model closes its sheet, and this stays true until the sheet is gone.
  var anySheetOpen: Bool { presentingSheet || mainWindowHasSheet }
}
