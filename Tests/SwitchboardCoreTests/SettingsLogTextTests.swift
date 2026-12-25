import Foundation
import Testing

@testable import SwitchboardCore

/// The lines that `logLine` writes to stderr while `body` runs, without their times. Tests that run at the same
/// time can add lines, so a test checks only that its own lines are there.
private func loggedLines(_ body: () throws -> Void) throws -> [String] {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("settings-log-\(UUID().uuidString)")
  FileManager.default.createFile(atPath: url.path, contents: nil)
  defer { try? FileManager.default.removeItem(at: url) }
  let file = try FileHandle(forWritingTo: url)
  let saved = dup(STDERR_FILENO)
  dup2(file.fileDescriptor, STDERR_FILENO)
  defer {
    dup2(saved, STDERR_FILENO)
    close(saved)
    try? file.close()
  }
  try body()
  let text = try String(contentsOf: url, encoding: .utf8)
  // Each line starts with an ISO 8601 time and a space.
  return text.split(separator: "\n").map { String($0.drop { $0 != " " }.dropFirst()) }
}

/// The exact text that config.json's lenient readers log for a value they skip.
@Suite(.serialized) struct SettingsLogTextTests {
  @Test func sessionNamesLogsEachBadField() throws {
    let lines = try loggedLines {
      _ = SessionNameSettings(parsing: ["enabled": "yes", "model": "", "timeoutSeconds": 0])
      _ = SessionNameSettings(parsing: "fast")
      _ = SessionNameSettings(parsing: .null)
    }
    for line in [
      "skipping sessionNames.enabled: its value must be true or false",
      "skipping sessionNames.model: its value must be a model name",
      "skipping sessionNames.timeoutSeconds: its value must be a number of seconds above 0",
      "skipping sessionNames: its value must be an object",
    ] {
      #expect(lines.contains(line), "\(lines)")
    }
  }

  @Test func managerSkillsLogsEachBadField() throws {
    let lines = try loggedLines {
      _ = ManagerSkillSettings(parsing: ["model": 3, "timeoutSeconds": -1])
      _ = ManagerSkillSettings(parsing: ["work"])
      _ = ManagerSkillSettings(parsing: .null)
    }
    for line in [
      "skipping managerSkills.model: its value must be a model name",
      "skipping managerSkills.timeoutSeconds: its value must be a number of seconds above 0",
      "skipping managerSkills: its value must be an object",
    ] {
      #expect(lines.contains(line), "\(lines)")
    }
  }

  @Test func sessionNamesLogsANullModel() throws {
    let lines = try loggedLines { _ = SessionNameSettings(parsing: ["model": .null]) }
    #expect(lines.contains("skipping sessionNames.model: its value must be a model name"), "\(lines)")
  }

  @Test func sessionNamesLogsANullTimeout() throws {
    let lines = try loggedLines { _ = SessionNameSettings(parsing: ["timeoutSeconds": .null]) }
    #expect(
      lines.contains("skipping sessionNames.timeoutSeconds: its value must be a number of seconds above 0"), "\(lines)")
  }

  @Test func managerSkillsLogsANullModel() throws {
    let lines = try loggedLines { _ = ManagerSkillSettings(parsing: ["model": .null]) }
    #expect(lines.contains("skipping managerSkills.model: its value must be a model name"), "\(lines)")
  }

  @Test func managerSkillsLogsANullTimeout() throws {
    let lines = try loggedLines { _ = ManagerSkillSettings(parsing: ["timeoutSeconds": .null]) }
    #expect(
      lines.contains("skipping managerSkills.timeoutSeconds: its value must be a number of seconds above 0"), "\(lines)"
    )
  }

  @Test func doneWorktreesLogsEachBadField() throws {
    let lines = try loggedLines {
      _ = DoneWorktreeSettings(parsing: ["remove": "false", "repos": ["o/r": ["remove": 0]]])
      _ = DoneWorktreeSettings(parsing: "off")
    }
    for line in [
      "skipping doneWorktrees.remove: its value must be true or false",
      "skipping doneWorktrees.repos.o/r.remove: its value must be true or false",
      "skipping doneWorktrees: its value must be an object",
    ] {
      #expect(lines.contains(line), "\(lines)")
    }
  }

  @Test func configLogsABadWaitOrBound() throws {
    let lines = try loggedLines {
      _ = try JSONCoding.decode(
        Config.self,
        from: #"""
          {"pasteSettleSeconds": -1, "stopWaitSeconds": "5", "reviewTimeoutSeconds": null,
           "removalDelaySeconds": 1.5, "removeDoneAfterDays": 366, "conversationHintTokens": "many"}
          """#)
    }
    for line in [
      "skipping pasteSettleSeconds: its value must be a number of seconds from 0 to 86400",
      "skipping stopWaitSeconds: its value must be a number of seconds from 0 to 86400",
      "skipping removalDelaySeconds: its value must be a whole number of seconds from 0 to 86400",
      "skipping removeDoneAfterDays: its value must be a whole number of days from 0 to 365",
      "skipping conversationHintTokens: its value must be a whole number of tokens from 0 to 10000000",
    ] {
      #expect(lines.contains(line), "\(lines)")
    }
  }
}
