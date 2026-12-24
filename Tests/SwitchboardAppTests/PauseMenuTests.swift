import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The context menu that a right-click in the middle of `view` opens. The window never shows.
@MainActor
private func contextMenu(of view: some View, model: BoardModel) throws -> NSMenu {
  _ = NSApplication.shared
  let host = NSHostingView(rootView: view.frame(width: 300, height: 80).environmentObject(model))
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 300, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
  window.isReleasedWhenClosed = false
  window.contentView = host
  host.layoutSubtreeIfNeeded()
  let point = host.convert(NSPoint(x: 150, y: 40), to: nil)
  let hit = try #require(host.superview?.hitTest(point))
  let event = try #require(
    NSEvent.mouseEvent(
      with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
      context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
  return try #require(sequence(first: hit, next: \.superview).lazy.compactMap { $0.menu(for: event) }.first)
}

/// SwiftUI fills a menu when it opens. This asks for the items first.
@MainActor
private func items(of menu: NSMenu) -> [NSMenuItem] {
  menu.delegate?.menuNeedsUpdate?(menu)
  menu.update()
  return menu.items.filter { !$0.isSeparatorItem }
}

/// The two places that offer Pause for an Inbox item.
private enum PausePlace: String, CaseIterable, CustomTestStringConvertible {
  case sessionMenu, inboxRow

  @MainActor func pauseItems(_ model: BoardModel) throws -> [NSMenuItem] {
    let session = needsItem("a")
    let menu =
      switch self {
      case .sessionMenu:
        try contextMenu(
          of: Color.gray.contentShape(Rectangle()).contextMenu { SessionMenuItems(session: session) }, model: model)
      case .inboxRow:
        try contextMenu(of: TriageRow(session: session, repo: nil, current: false), model: model)
      }
    let pause = try #require(items(of: menu).first { $0.title == "Pause" })
    return items(of: try #require(pause.submenu))
  }
}

/// The Pause menu's time presets in each place that offers Pause.
@MainActor
@Suite struct PauseMenuTests {
  /// "Tomorrow (Tue 09:00)" without the weekday, which depends on today.
  static func dayless(_ title: String) -> String {
    title.replacing(#/\((Sun|Mon|Tue|Wed|Thu|Fri|Sat) /#, with: "(")
  }

  @Test(arguments: PausePlace.allCases)
  private func pauseOffersEachTimePreset(_ place: PausePlace) throws {
    let titles = try place.pauseItems(offlineModel()).map { Self.dayless($0.title) }

    #expect(
      titles == [
        "Until Resumed", "15 minutes", "1 hour", "3 hours", "Tomorrow (09:00)", "Next Monday (09:00)",
        "Pick a Time…",
      ])
  }

  @Test(arguments: PausePlace.allCases)
  private func pickATimeOpensThePausePicker(_ place: PausePlace) throws {
    let model = offlineModel()
    let item = try #require(try place.pauseItems(model).last)
    let menu = try #require(item.menu)

    menu.performActionForItem(at: menu.index(of: item))

    #expect(model.pickingPauseTime == "a")
  }
}
