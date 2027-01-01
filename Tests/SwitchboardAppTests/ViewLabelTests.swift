import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct ViewLabels {
  /// The rail and the View menu's Show items read these titles.
  @Test func mainViewTitlesKeepTheRailAndMenuOrder() {
    #expect(
      MainView.allCases.map(\.title) == ["Inbox", "Sessions", "Board", "Chats", "Issues", "Loops", "Self-driving"])
  }

  /// The Issues view's scope picker shows these titles.
  @Test func issueScopeTitlesKeepThePickerOrder() {
    #expect(IssueScope.allCases.map(\.title) == ["Mine", "Team", "All"])
  }

  /// The View menu binds Show Inbox, Show Board, Show Issues, Show Loops, and Show Self-driving to ⌘1 to ⌘5. Show Sessions
  /// and Show Chats have no key.
  @Test func mainViewShortcutKeysAreOneToFive() {
    #expect(
      TabDescriptor.builtIn.compactMap { $0.shortcut?.binding }
        == ["1", "2", "3", "4", "5"].map { KeyboardShortcut($0) })
  }

  /// The navigation history menu shows these symbols next to each place.
  @Test func mainViewSymbolsMatchTheHistoryIcons() {
    #expect(
      MainView.allCases.map(\.symbol) == [
        "tray", "rectangle.stack", "square.grid.3x3", "bubble.left.and.bubble.right", "smallcircle.filled.circle",
        "clock.arrow.circlepath", "sparkles",
      ])
  }
}
