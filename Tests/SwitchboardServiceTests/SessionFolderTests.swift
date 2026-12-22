import Foundation
import Testing

@testable import SwitchboardService

/// `Service.folder(_:isAtOrInside:)` for a session's folder that is gone, and for one that exists. `real/worktrees` exists, `link` is a symlink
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

  /// The folder's parent is gone too, so a `.` between the two names is among the names that are gone.
  @Test func aDotBelowAGoneFolderIsNoFolder() {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path

    #expect(Service.folder("\(base)/worktrees/./topic", isAtOrInside: "\(base)/worktrees/topic"))
  }

  /// `/tmp` is a symlink to `/private/tmp`, so a resolved path and the path of a folder that is gone differ there.
  @Test(arguments: [
    ("real/topic", true), ("link/topic", true), ("link/topic/gone", true), ("link/topic-2", false),
    ("link", false), ("link/other/topic", false),
  ])
  func aFolderThatExistsMatchesThroughASymlink(path: String, matches: Bool) throws {
    let base = "/tmp/\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: base) }
    try FileManager.default.createDirectory(atPath: "\(base)/real/topic", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: "\(base)/link", withDestinationPath: "\(base)/real")

    #expect(Service.folder("\(base)/\(path)", isAtOrInside: "\(base)/real/topic") == matches)
  }

  /// On a volume that keeps letter case, two folders whose names differ only in case are two folders.
  @Test func foldersThatExistMatchByTheVolumesOwnSpelling() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: base) }
    try FileManager.default.createDirectory(atPath: "\(base)/topic", withIntermediateDirectories: true)
    let ignoresCase = FileManager.default.fileExists(atPath: "\(base)/TOPIC")
    try FileManager.default.createDirectory(atPath: "\(base)/TOPIC", withIntermediateDirectories: true)

    #expect(Service.folder("\(base)/TOPIC", isAtOrInside: "\(base)/topic") == ignoresCase)
  }
}
