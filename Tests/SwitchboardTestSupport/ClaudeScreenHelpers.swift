import Foundation
import Testing

@testable import SwitchboardCore

/// A screen that `TerminalHost.screen` captured from Claude Code 2.1.317.
/// The `prompt-*` screens come from 2.1.322 with their colors. Their files
/// store each ESC as ␛, because `gh pr diff` refuses a diff that holds raw
/// escape sequences. The `355-*` and `trust-355-*` screens come from 2.1.355,
/// and the `trust-351-*` screens come from 2.1.351.
public func screenFixture(_ name: String) throws -> String {
  let dir = coreFixtures.appendingPathComponent("screens")
  return try String(contentsOf: dir.appendingPathComponent("\(name).txt"), encoding: .utf8)
    .replacingOccurrences(of: "␛", with: "\u{1B}")
}

/// The data of a hook event that Claude Code sent, with the user's name
/// written as "someone".
public func eventFixture(_ name: String) throws -> JSON {
  let dir = coreFixtures.appendingPathComponent("events")
  let text = try String(contentsOf: dir.appendingPathComponent("\(name).json"), encoding: .utf8)
  return try JSONCoding.decode(JSON.self, from: text)
}

public func bashCard(_ command: String) -> Card {
  let input: [String: JSON] = ["command": .string(command)]
  return facts(promptTurn(tool("Bash", input, id: "b1"), tool("Bash", input))).cards[0]
}

public func fruitCard() -> Card { facts(questionTurn()).cards[0] }

public func dialog(_ fixture: String) throws -> [String] {
  try #require(ClaudeScreen.dialog(screenFixture(fixture)))
}

/// The cwd of the session whose Edit, Write, and Read dialogs Claude Code
/// 2.1.322 drew in the captured screens.
public let capturedCwd = "/private/tmp/sbt.Cap173/work"

public let capturedNotes = "\(capturedCwd)/notes.txt"

/// A card for a file tool. The cwd goes in the PermissionRequest, as Claude
/// Code sends it.
public func fileCard(_ name: String, _ input: [String: JSON], cwd: String? = capturedCwd) -> Card {
  var request = tool(name, input)
  if let cwd { request["cwd"] = .string(cwd) }
  return facts(promptTurn(tool(name, input, id: "e1"), request)).cards[0]
}

/// By default the edit of edit-open.txt: "beta" becomes "BETA" in notes.txt,
/// which holds alpha, beta, and gamma.
public func editCard(
  _ path: String = capturedNotes, old: String = "beta", new: String = "BETA", replaceAll: Bool? = nil,
  cwd: String? = capturedCwd
) -> Card {
  var input: [String: JSON] = ["file_path": .string(path), "old_string": .string(old), "new_string": .string(new)]
  if let replaceAll { input["replace_all"] = .bool(replaceAll) }
  return fileCard("Edit", input, cwd: cwd)
}

public func writeCard(_ path: String, _ content: String, cwd: String? = capturedCwd) -> Card {
  fileCard("Write", ["file_path": .string(path), "content": .string(content)], cwd: cwd)
}

public func readCard(_ path: String = "/etc/hosts", _ extra: [String: JSON] = [:], cwd: String? = capturedCwd) -> Card {
  fileCard("Read", extra.merging(["file_path": .string(path)]) { a, _ in a }, cwd: cwd)
}

/// The dialog of a captured screen with some lines drawn differently. Each
/// line is named by its text without trailing spaces, and the name must
/// match exactly one line of the screen. That line becomes the given rows.
public func redrawnDialog(_ fixture: String, _ rows: [(String, [String])]) throws -> [String] {
  var lines = try screenFixture(fixture).components(separatedBy: "\n")
  for (line, drawn) in rows {
    let hits = lines.indices.filter {
      lines[$0].replacingOccurrences(of: " +$", with: "", options: .regularExpression) == line
    }
    try #require(hits.count == 1, "\"\(line)\" is on \(hits.count) lines of \(fixture)")
    lines.replaceSubrange(hits[0]...hits[0], with: drawn)
  }
  return try #require(ClaudeScreen.dialog(lines.joined(separator: "\n")))
}

public func redrawnDialog(_ fixture: String, _ line: String, _ rows: [String]) throws -> [String] {
  try redrawnDialog(fixture, [(line, rows)])
}
