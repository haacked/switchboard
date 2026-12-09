import Testing

@testable import SwitchboardService

@Suite struct PaneRowTests {
  @Test func readsALivePane() {
    let rows = PaneRow.parse("s9azgg-claude\t5601\t0\t2\n")
    #expect(rows["s9azgg-claude"]?.pid == 5601)
    #expect(rows["s9azgg-claude"]?.dead == false)
    #expect(rows["s9azgg-claude"]?.clients == 2)
  }

  @Test func readsTheTmuxServersPid() {
    let rows = PaneRow.parse("s9azgg-claude\t5601\t0\t2\t5590\n")
    #expect(rows["s9azgg-claude"]?.server == 5590)
    #expect(PaneRow.parse("s9azgg-claude\t5601\t0\t2\n")["s9azgg-claude"]?.server == 0)
  }

  /// tmux 3.8 prints no pid for a pane whose program exited. 3.7 printed the
  /// old pid. This is the output of tmux 3.8 on a GitHub Actions runner.
  @Test func keepsADeadPaneThatTmuxGivesNoPid() {
    let rows = PaneRow.parse("s9azgg-claude\t\t1\t0\ns9azgg-shell\t5574\t0\t0\n")
    #expect(Set(rows.keys) == ["s9azgg-claude", "s9azgg-shell"])
    #expect(rows["s9azgg-claude"]?.dead == true)
    #expect(rows["s9azgg-claude"]?.pid == 0)
    #expect(rows["s9azgg-shell"]?.pid == 5574)
  }

  @Test func keepsAPaneWhoseOtherFieldsAreEmpty() {
    let rows = PaneRow.parse("a\t\t\t\nb\t7\t0\t\n")
    #expect(rows["a"]?.dead == false)
    #expect(rows["a"]?.pid == 0)
    #expect(rows["a"]?.clients == 0)
    #expect(rows["b"]?.pid == 7)
    #expect(rows["b"]?.clients == 0)
  }

  @Test func keepsAPaneWithMissingTrailingFields() {
    #expect(PaneRow.parse("a\t5\n")["a"]?.pid == 5)
    #expect(PaneRow.parse("a\n")["a"] != nil)
  }

  /// A program in a pane can open a second window in the pane's tmux session. The row keeps the first pane's pid
  /// and lists every live pane.
  @Test func coversEveryPaneOfATmuxSession() {
    let rows = PaneRow.parse("s9azgg-shell\t5601\t0\t0\ns9azgg-shell\t7777\t0\t0\ns9azgg-shell\t8888\t1\t0\n")
    #expect(rows["s9azgg-shell"]?.pid == 5601)
    #expect(rows["s9azgg-shell"]?.dead == false)
    #expect(rows["s9azgg-shell"]?.livePids == [5601, 7777])
  }

  /// A tmux session is dead only when every pane in it exited, so sbd never closes a shell whose second window
  /// still runs.
  @Test(arguments: ["s\t\t1\t0\ns\t7777\t0\t0\n", "s\t7777\t0\t0\ns\t\t1\t0\n"])
  func aTmuxSessionWithALivePaneIsNotDead(_ output: String) {
    let row = PaneRow.parse(output)["s"]
    #expect(row?.dead == false)
    #expect(row?.pid == 7777)
    #expect(row?.livePids == [7777])
  }

  @Test func aTmuxSessionWhosePanesAllExitedIsDead() {
    let row = PaneRow.parse("s\t\t1\t0\ns\t\t1\t0\n")["s"]
    #expect(row?.dead == true)
    #expect(row?.livePids == [])
  }

  @Test func skipsABlankLine() {
    #expect(PaneRow.parse("\n\t\t\t\n").isEmpty)
    #expect(PaneRow.parse("").isEmpty)
  }
}
