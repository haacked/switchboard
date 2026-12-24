import SwitchboardCore
import Testing

/// `sb snooze` and `sb unsnooze` each print what to run instead.
@Suite(.blocking(timeLimit: .seconds(60))) struct SbSnoozePointerTests {
  /// Runs `sb` with no sbd, and checks that it fails with one line that names both commands.
  private func expectPointer(_ args: [String], sourceLocation: SourceLocation = #_sourceLocation) throws {
    let sbd = try Instance(startingSbd: false)

    let r = try sbd.run(args)

    let lines = (r.stdout + r.stderr).split(separator: "\n")
    #expect(r.status == 1, sourceLocation: sourceLocation)
    #expect(lines.count == 1, "\(lines)", sourceLocation: sourceLocation)
    #expect(lines.first?.contains("sb pause") == true, "\(lines)", sourceLocation: sourceLocation)
    #expect(lines.first?.contains("sb resume") == true, "\(lines)", sourceLocation: sourceLocation)
  }

  @Test(arguments: [
    ["snooze"], ["snooze", "s1"], ["snooze", "s1", "--until", "2h"], ["snooze", "s1", "--for", "30m"],
  ])
  func sbSnoozePointsToPause(_ args: [String]) throws {
    try expectPointer(args)
  }

  @Test(arguments: [["unsnooze"], ["unsnooze", "s1"], ["unsnooze", "--json", "s1"]])
  func sbUnsnoozePointsToResume(_ args: [String]) throws {
    try expectPointer(args)
  }
}
