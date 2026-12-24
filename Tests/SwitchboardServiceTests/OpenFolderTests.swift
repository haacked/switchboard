import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// The moves of the user's files out of a worktree and back. None replaces an entry or leaves its folder.
@Suite struct OpenFolderTests {
  private let fm = FileManager.default
  private let root = "\(NSTemporaryDirectory())sb-open-\(UUID().uuidString.prefix(8))"
  private var worktree: String { "\(root)/worktree" }
  private var saved: String { "\(root)/saved" }
  private var outside: String { "\(root)/outside" }

  init() throws {
    for folder in [worktree, saved, outside] {
      try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
  }

  private func write(_ text: String, _ path: String) throws {
    try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
  }

  private func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

  private func mode(_ path: String) -> Int? {
    (try? fm.attributesOfItem(atPath: path))?[.posixPermissions] as? Int
  }

  /// Puts a symlink to `outside` in place of the folder, and moves the folder itself to `<folder>.old`.
  private func swap(_ folder: String) throws {
    try fm.moveItem(atPath: folder, toPath: "\(folder).old")
    try fm.createSymbolicLink(atPath: folder, withDestinationPath: outside)
  }

  private func putBack() throws -> MoveBack {
    var moves = MoveBack(afterMove: {})
    try moves.run(from: OpenFolder(saved), to: OpenFolder(worktree))
    return moves
  }

  @Test func aMoveMakesPrivateFoldersOnTheWay() throws {
    defer { try? fm.removeItem(atPath: root) }
    try write("mine", "\(worktree)/a/b/.env")
    try fm.createDirectory(atPath: "\(saved)/a", withIntermediateDirectories: false)
    chmod("\(saved)/a", 0o755)

    try OpenFolder(worktree).move(path: "a/b/.env", toPrivate: OpenFolder(saved))

    #expect(text("\(saved)/a/b/.env") == "mine")
    #expect(mode("\(saved)/a") == 0o700)
    #expect(mode("\(saved)/a/b") == 0o700)
    #expect(!fm.fileExists(atPath: "\(worktree)/a/b/.env"))
  }

  @Test func aMoveDoesNotReplaceASavedFile() throws {
    defer { try? fm.removeItem(atPath: root) }
    try write("new", "\(worktree)/.env")
    try write("old", "\(saved)/.env")

    #expect(throws: APIError.self) { try OpenFolder(worktree).move(path: ".env", toPrivate: OpenFolder(saved)) }

    #expect(text("\(worktree)/.env") == "new")
    #expect(text("\(saved)/.env") == "old")
  }

  @Test(arguments: ["worktree", "saved"])
  func aMoveFollowsNoSymlinkOnTheWay(_ side: String) throws {
    defer { try? fm.removeItem(atPath: root) }
    if side == "worktree" { try write("theirs", "\(outside)/.env") }
    try write("mine", "\(worktree)/config/.env")
    try fm.createDirectory(atPath: "\(saved)/config", withIntermediateDirectories: false)
    try swap("\(root)/\(side)/config")

    #expect(throws: APIError.self) { try OpenFolder(worktree).move(path: "config/.env", toPrivate: OpenFolder(saved)) }

    #expect(text("\(outside)/.env") == (side == "worktree" ? "theirs" : nil))
    #expect(text("\(worktree)/config\(side == "worktree" ? ".old" : "")/.env") == "mine")
  }

  /// Swift counts the slash and the mark after it as one character.
  @Test func aNameThatStartsWithACombiningMarkFollowsNoSymlinkEither() throws {
    defer { try? fm.removeItem(atPath: root) }
    try write("theirs", "\(outside)/\u{301}x")
    try fm.createSymbolicLink(atPath: "\(worktree)/config", withDestinationPath: outside)
    try fm.createDirectory(atPath: "\(saved)/config", withIntermediateDirectories: true)

    #expect(throws: APIError.self) {
      try OpenFolder(worktree).move(path: "config/\u{301}x", toPrivate: OpenFolder(saved))
    }

    #expect(text("\(outside)/\u{301}x") == "theirs")
  }

  @Test(arguments: ["../outside/.env", "a/../../outside/.env", "", "./x"])
  func aPathThatLeavesTheFolderIsRefused(_ path: String) throws {
    defer { try? fm.removeItem(atPath: root) }
    try write("theirs", "\(outside)/.env")

    #expect(throws: APIError.self) { try OpenFolder(worktree).move(path: path, toPrivate: OpenFolder(saved)) }

    #expect(text("\(outside)/.env") == "theirs")
  }

  /// The swap comes after the folder was opened, where a path would now lead outside.
  @Test func aParentThatBecomesASymlinkBeforeTheMoveTakesNothingOutside() throws {
    defer { try? fm.removeItem(atPath: root) }
    try write("mine", "\(saved)/.env")
    try write("x", "\(worktree)/config/tracked")
    let config = try OpenFolder(worktree).folder("config")
    try swap("\(worktree)/config")

    #expect(try OpenFolder(saved).move(".env", to: config) == 0)

    #expect(try fm.subpathsOfDirectory(atPath: outside).isEmpty)
    #expect(text("\(worktree)/config.old/.env") == "mine")
    #expect(!config.isAt("\(worktree)/config"))
    #expect(config.isAt("\(worktree)/config.old"))
  }

  @Test func aSymlinkIsNotOpenedAsAFolder() throws {
    defer { try? fm.removeItem(atPath: root) }
    try swap(worktree)

    #expect(throws: APIError.self) { try OpenFolder(worktree) }
  }

  @Test func aSymlinkMovesAsItself() throws {
    defer { try? fm.removeItem(atPath: root) }
    try write("theirs", "\(outside)/theirs.txt")
    try fm.createSymbolicLink(atPath: "\(worktree)/link", withDestinationPath: outside)

    try OpenFolder(worktree).move(path: "link", toPrivate: OpenFolder(saved))

    #expect(try fm.destinationOfSymbolicLink(atPath: "\(saved)/link") == outside)
    #expect(text("\(outside)/theirs.txt") == "theirs")
  }

  @Test func aPutBackMergesFoldersAndLeavesTakenEntriesSaved() throws {
    defer { try? fm.removeItem(atPath: root) }
    for path in [".notes/plan.md", ".notes/deep/a", ".notes/deep/b", ".env", "empty/x"] {
      try write("mine", "\(saved)/\(path)")
    }
    try write("theirs", "\(worktree)/.notes/plan.md")
    try write("theirs", "\(worktree)/.notes/deep/a")
    try fm.createDirectory(atPath: "\(worktree)/empty", withIntermediateDirectories: false)

    let moves = try putBack()

    #expect(moves.moved == [".env", ".notes/deep/b", "empty/x"])
    #expect(moves.stayed == [".notes/deep/a", ".notes/plan.md"])
    #expect(text("\(worktree)/.notes/plan.md") == "theirs")
    #expect(text("\(worktree)/.notes/deep/a") == "theirs")
    #expect(text("\(saved)/.notes/plan.md") == "mine")
    #expect(text("\(saved)/.notes/deep/a") == "mine")
    #expect(try fm.contentsOfDirectory(atPath: saved) == [".notes"])
  }

  /// A name that differs only by letter case is the same place on this Mac's volume, and another one on Linux.
  @Test func aPutBackReplacesNoEntryWithAnotherLetterCase() throws {
    defer { try? fm.removeItem(atPath: root) }
    try write("mine", "\(saved)/Notes.txt")
    try write("theirs", "\(worktree)/notes.txt")

    _ = try putBack()

    #expect(text("\(worktree)/notes.txt") == "theirs")
    #expect(text("\(saved)/Notes.txt") ?? text("\(worktree)/Notes.txt") == "mine")
  }

  /// Others could read a file of a private folder once it is in one that is open to them.
  @Test func aFolderOnBothSidesKeepsOnlyThePermissionsOfBoth() throws {
    defer { try? fm.removeItem(atPath: root) }
    for path in ["private/x", "open/x", "mixed/x"] {
      try write("mine", "\(saved)/\(path)")
      try write("theirs", "\(worktree)/\(path).new")
    }
    chmod(saved, 0o755)
    chmod("\(saved)/private", 0o700)
    chmod("\(worktree)/open", 0o700)
    chmod("\(saved)/mixed", 0o750)
    chmod("\(worktree)/mixed", 0o705)

    _ = try putBack()

    #expect(mode("\(worktree)/private") == 0o700)
    #expect(mode("\(worktree)/open") == 0o700)
    #expect(mode("\(worktree)/mixed") == 0o700)
    #expect(mode(worktree) == 0o755)
  }

  /// `files` holds folders that sbd made private. `access` has the permissions that they had before.
  @Test func aFolderThatSbdMadeGetsItsPermissionsBack() throws {
    defer { try? fm.removeItem(atPath: root) }
    try write("mine", "\(saved)/a/b/x")
    for path in ["a", "a/b"] { chmod("\(saved)/\(path)", 0o700) }
    let group = Int(try #require(linkStatus("\(saved)/a")).st_gid)
    let access = [
      "": FolderAccess(mode: 0o755, group: group), "a": FolderAccess(mode: 0o755, group: group),
      "a/b": FolderAccess(mode: 0o750, group: group), "gone": FolderAccess(mode: 0o755, group: group),
    ]
    let files = try OpenFolder(saved)

    try files.openMadeFolders(access)
    var moves = MoveBack(afterMove: {})
    try moves.run(from: files, to: OpenFolder(worktree), access: access[""])

    #expect(moves.moved == ["a"])
    #expect(mode("\(worktree)/a") == 0o755)
    #expect(mode("\(worktree)/a/b") == 0o750)
  }

  /// A folder of another group can let in users that the first one kept out.
  @Test(arguments: [(0o750, 0o000), (0o755, 0o055), (0o705, 0o000), (0o775, 0o055)])
  func anotherGroupGetsOnlyWhatOthersAlsoHad(_ mode: Int, _ expected: Int) {
    #expect(FolderAccess(mode: mode, group: 20).openBits(forGroup: 21) == expected)
    #expect(FolderAccess(mode: mode, group: 20).openBits(forGroup: 20) == mode & 0o077)
  }

  @Test func aFolderWithAnAccessControlListOnEitherSideGetsNothing() throws {
    defer { try? fm.removeItem(atPath: root) }
    for path in ["mine/x", "theirs/x"] {
      try write("mine", "\(saved)/\(path)")
      try write("theirs", "\(worktree)/\(path).new")
    }
    for folder in ["\(saved)/mine", "\(worktree)/theirs"] {
      let chmod = try Process.run(
        URL(fileURLWithPath: "/bin/chmod"), arguments: ["+a", "nobody deny list,search", folder])
      chmod.waitUntilExit()
      try #require(chmod.terminationStatus == 0)
    }

    #expect(try putBack().stayed == ["mine", "theirs"])

    #expect(text("\(saved)/mine/x") == "mine")
    #expect(text("\(saved)/theirs/x") == "mine")
  }

  /// sbd's limit is 256 open files, and each level of two trees would hold two.
  @Test func aDeepTreeOnBothSidesKeepsFewFoldersOpen() throws {
    defer { try? fm.removeItem(atPath: root) }
    let deep = Array(repeating: "d", count: 200).joined(separator: "/")
    try write("mine", "\(saved)/\(deep)/x")
    try fm.createDirectory(atPath: "\(worktree)/\(deep)", withIntermediateDirectories: true)
    func number(_ path: String) -> ino_t { linkStatus(path)?.st_ino ?? 0 }
    var numbers = Set([number(saved), number(worktree)])
    for path in try fm.subpathsOfDirectory(atPath: root) { numbers.insert(number("\(root)/\(path)")) }
    var most = 0
    var moves = MoveBack(afterMove: {
      let open = (0..<10_000).filter { descriptor in
        var status = stat()
        return fstat(Int32(descriptor), &status) == 0 && numbers.contains(status.st_ino)
      }
      most = max(most, open.count)
    })

    try moves.run(from: OpenFolder(saved), to: OpenFolder(worktree))

    #expect(moves.moved == ["\(deep)/x"])
    #expect((1...8).contains(most), "\(most) folders were open")
    #expect(text("\(worktree)/\(deep)/x") == "mine")
    #expect(try fm.contentsOfDirectory(atPath: saved).isEmpty)
  }

  /// Each kind of entry in the way of a saved folder.
  @Test(arguments: ["file", "symlink", "dangling symlink"])
  func aSavedFolderStaysWhenItsPlaceIsNoFolder(_ kind: String) throws {
    defer { try? fm.removeItem(atPath: root) }
    try write("mine", "\(saved)/.notes/plan.md")
    switch kind {
    case "file": try write("theirs", "\(worktree)/.notes")
    case "symlink": try fm.createSymbolicLink(atPath: "\(worktree)/.notes", withDestinationPath: outside)
    default: try fm.createSymbolicLink(atPath: "\(worktree)/.notes", withDestinationPath: "/nowhere")
    }

    let moves = try putBack()

    #expect(moves.stayed == [".notes"])
    #expect(text("\(saved)/.notes/plan.md") == "mine")
    #expect(try fm.contentsOfDirectory(atPath: outside).isEmpty)
  }

  @Test func aPutBackThatFailsContinuesLater() throws {
    defer { try? fm.removeItem(atPath: root) }
    for path in ["a", "config/app", "z"] { try write("mine", "\(saved)/\(path)") }
    try write("x", "\(worktree)/config/tracked")
    chmod("\(worktree)/config", 0o500)

    #expect(throws: APIError.self) { try putBack() }

    #expect(text("\(worktree)/a") == "mine")
    #expect(text("\(saved)/config/app") == "mine")
    #expect(text("\(saved)/z") == "mine")
    chmod("\(worktree)/config", 0o755)
    #expect(try putBack().moved == ["config/app", "z"])
    #expect(text("\(worktree)/config/app") == "mine")
  }

  @Test func itReadsTheUmaskAndLeavesNoFile() throws {
    defer { try? fm.removeItem(atPath: root) }
    let shell = try runCommand("/bin/sh", ["-c", "umask"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)

    #expect(try OpenFolder(outside).umask() == Int(shell, radix: 8))

    #expect(try fm.contentsOfDirectory(atPath: outside).isEmpty)
  }

  @Test(arguments: [
    ("https://github.com/acme/dep.git", true), ("ssh://git@github.com/acme/dep", true),
    ("git@github.com:acme/dep.git", true), ("/srv/dep.git", false), ("../dep.git", false), ("dep.git", false),
    ("file:///srv/dep.git", false), ("FILE:///srv/dep.git", false), ("./a:b", false), ("ext::sh -c x", false),
    ("", false), (":x", false),
  ])
  func onlyAURLThatNamesAHostIsANetworkURL(_ url: String, _ expected: Bool) {
    #expect(Service.isNetworkURL(url) == expected)
  }
}
