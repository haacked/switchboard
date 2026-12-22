import Foundation
import Testing

@testable import SwitchboardService

/// `Service.folder(_:isAtOrInside:)` for a session's folder that is gone. `real/worktrees` exists, `link` is a symlink
/// to `real`, and `alias` is a symlink to the gone folder `real/worktrees/topic`.
@Suite struct SessionFolderTests {
  @Test(arguments: [
    ("real/worktrees/topic", true),
    ("real/worktrees/topic/nested", true),
    ("link/worktrees/topic", true),
    ("link/worktrees/TOPIC", true),
    ("real/worktrees/TOPIC/nested", true),
    ("alias", true),
    ("alias/nested", true),
    ("real/worktrees/gone/../topic", true),
    ("real/worktrees/./topic", true),
    ("real/worktrees/topic-2", false),
    ("real/worktrees", false),
    ("real/worktrees/other", false),
    ("elsewhere/topic", false),
  ])
  func aGoneFolderMatchesEverySpellingOfItsPath(path: String, matches: Bool) throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: base) }
    try FileManager.default.createDirectory(atPath: "\(base)/real/worktrees", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: "\(base)/link", withDestinationPath: "\(base)/real")
    try FileManager.default.createSymbolicLink(
      atPath: "\(base)/alias", withDestinationPath: "link/worktrees/./topic")

    #expect(Service.folder("\(base)/\(path)", isAtOrInside: "\(base)/real/worktrees/topic") == matches)
  }
}
