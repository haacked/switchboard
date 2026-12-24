import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// What `git status` of a folder leaves out.
@Suite struct FolderSearchTests {
  private func folder(_ files: [String]) throws -> String {
    let root = "\(NSTemporaryDirectory())sb-search-\(UUID().uuidString.prefix(8))"
    for file in files {
      let path = "\(root)/\(file)"
      try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      try "x".write(toFile: path, atomically: true, encoding: .utf8)
    }
    return root
  }

  private func lock(_ path: String) throws {
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
  }

  private func unlock(_ path: String) { chmod(path, 0o755) }

  @Test(arguments: [
    ("/a/b", "/a/b", true), ("/a/b/c", "/a/b", true), ("/a/bc", "/a/b", false), ("/a", "/a/b", false),
    ("/a/b", "/", true), ("/a/b", "/a/", true),
  ])
  func aPathIsAtOrBelowItsFolders(_ path: String, _ root: String, _ expected: Bool) {
    #expect(isPath(path, atOrBelow: root) == expected)
  }

  /// A combining mark after the slash makes one character with it, and git and the disk still see two.
  @Test func aNameThatStartsWithACombiningMarkIsBelowItsFolder() {
    #expect(isPath("/a/\u{301}b", atOrBelow: "/a"))
  }

  #if os(macOS)
    /// git composes a name, and the disk decomposes it. The path doesn't have to exist, so nothing can resolve it.
    @Test(arguments: ["/w/caf\u{e9}", "/w/cafe\u{301}"], ["/w/caf\u{e9}", "/w/cafe\u{301}"])
    func eitherFormOfAnAccentNamesTheSameFolder(_ path: String, _ root: String) {
      #expect(isPath(path, atOrBelow: root))
      #expect(isPath("\(path)/build/x", atOrBelow: root))
      #expect(Service.folder("\(path)/build", isAtOrInside: root))
      #expect(!isPath("\(path)-2", atOrBelow: root))
    }
  #endif

  @Test func itFindsEachGitEntryBesidesTheFoldersOwn() throws {
    let root = try folder([".git", "a/.git/HEAD", "a/b/.git", "c/.GIT/config", "d/x.git/y", "e/.gitignore"])
    defer { try? FileManager.default.removeItem(atPath: root) }
    try FileManager.default.createSymbolicLink(atPath: "\(root)/link", withDestinationPath: "\(root)/a")

    let found = try FolderSearch(root, besides: ".git")

    #expect(found.gitEntries.sorted() == ["a/.git", "a/b/.git", "c/.GIT"])
    #expect(found.bareRepositories.isEmpty)
    #expect(found.unreadable == nil)
    #expect(try FolderSearch(root).gitEntries.count == 4)
  }

  @Test func itFindsEachPipeOutsideAGitFolder() throws {
    let root = try folder(["a/file", "a/.git/HEAD"])
    defer { try? FileManager.default.removeItem(atPath: root) }
    try FileManager.default.createSymbolicLink(atPath: "\(root)/link", withDestinationPath: "/nowhere")
    try #require(mkfifo("\(root)/a/pipe", 0o600) == 0)
    try #require(mkfifo("\(root)/a/.git/pipe", 0o600) == 0)

    #expect(try FolderSearch(root).specialFiles == ["a/pipe"])
  }

  @Test func itFindsEachRepositoryOfAnotherToolOutsideAGitFolder() throws {
    let root = try folder([
      "a/.hg/store/x", "b/.SVN/x", "c/.jj/repo/x", "d/.git/.hg/x", "e/.hg", "f/.hgignore", "g/.sl/x", "h/.bzr/x",
      "i/_darcs/x",
      "j/.pijul/x", "k/.fslckout", "l/_FOSSIL_", "m/.fslckout/x", "n/.git/.fslckout",
    ])
    defer { try? FileManager.default.removeItem(atPath: root) }

    #expect(
      try FolderSearch(root).otherRepositories.sorted() == [
        "a/.hg", "b/.SVN", "c/.jj", "g/.sl", "h/.bzr", "i/_darcs", "j/.pijul", "k/.fslckout", "l/_FOSSIL_",
      ])
  }

  @Test func itFindsABareRepositoryButNotTheOneInAGitFolder() throws {
    let root = try folder([
      "bare/HEAD", "bare/objects/x", "bare/refs/x", "part/HEAD", "part/refs/x", "repo/.git/HEAD", "repo/.git/objects/x",
      "repo/.git/refs/x", "other/head", "other/OBJECTS/x", "other/Refs/x",
    ])
    defer { try? FileManager.default.removeItem(atPath: root) }

    let found = try FolderSearch(root)

    #expect(found.bareRepositories.sorted() == ["bare", "other"])
    #expect(found.gitEntries == ["repo/.git"])
  }

  /// `find` exits 0 for a file that it can't open.
  @Test(arguments: ["a/locked", "a/locked.txt", "a/.git/locked.txt"])
  func itNamesAnEntryThatCannotBeRead(_ path: String) throws {
    let root = try folder([path.hasSuffix(".txt") ? path : "\(path)/x"])
    try lock("\(root)/\(path)")
    defer {
      unlock("\(root)/\(path)")
      try? FileManager.default.removeItem(atPath: root)
    }

    #expect(try FolderSearch(root).unreadable?.path == path)
  }

  @Test func aMissingFolderAndAnExpiredLimitThrow() throws {
    let root = try folder(["a/x"])
    defer { try? FileManager.default.removeItem(atPath: root) }

    #expect(throws: APIError.self) { try FolderSearch("\(root)/none") }
    #expect(throws: APIError.self) { try FolderSearch(root, limit: -1) }
  }
}
