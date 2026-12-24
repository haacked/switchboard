import Foundation
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct LetterCaseResumeTests: ResumesInGoneWorktrees {
  /// It needs a disk that ignores letter case.
  @Test func aScriptRunInFlightAtThePathInOtherLetterCaseRefusesTheResumeUntilItEnds() throws {
    try expectRefusalWhileAScriptRuns("another session at the path in other letter case")
  }
}
