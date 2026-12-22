import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct ViewPickerLabels {
  @Test func showsTheCountWithoutParentheses() {
    #expect(ContentView.viewLabel("Inbox", 5) == "Inbox 5")
  }

  @Test func leavesOutAZeroCount() {
    #expect(ContentView.viewLabel("Issues", 0) == "Issues")
  }

  /// The toolbar picker and the View menu's Show items read these titles.
  @Test func mainViewTitlesKeepThePickerAndMenuOrder() {
    #expect(MainView.allCases.map(\.title) == ["Inbox", "Board", "Issues", "Loops", "Self-driving"])
  }

  /// The Issues view's scope picker shows these titles.
  @Test func issueScopeTitlesKeepThePickerOrder() {
    #expect(IssueScope.allCases.map(\.title) == ["Mine", "Team", "All"])
  }

  /// The View menu binds Show Inbox, Show Board, Show Issues, Show Loops, and Show Self-driving to ⌘1 to ⌘5.
  @Test func mainViewShortcutKeysAreOneToFive() {
    #expect(
      TabDescriptor.builtIn.map { $0.shortcut?.binding } == ["1", "2", "3", "4", "5"].map { KeyboardShortcut($0) })
  }

  /// The navigation history menu shows these symbols next to each place.
  @Test func mainViewSymbolsMatchTheHistoryIcons() {
    #expect(
      MainView.allCases.map(\.symbol) == [
        "tray", "square.grid.3x3", "smallcircle.filled.circle", "clock.arrow.circlepath", "sparkles",
      ])
  }
}
