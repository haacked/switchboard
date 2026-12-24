import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A way for a repository to make git run a command. Each one leaves the file `marker` when git runs it.
struct GitTrap: Sendable, CustomTestStringConvertible {
  let testDescription: String
  /// The git command that runs it.
  let command: [String]
  /// Sets the trap in the checkout, with the command that leaves the marker.
  let set: @Sendable (_ checkout: String, _ mark: String) throws -> Void
  /// What the user's own config holds, with the command that leaves the marker.
  var userConfig: @Sendable (_ mark: String) -> String = { _ in "" }
  /// Whether the config of the repository holds a setting that no clone writes, so that sbd starts no other git there.
  var isRefused = true

  static let status = [
    "status", "--porcelain", "--ignored=matching", "--untracked-files=normal", "--ignore-submodules=dirty",
  ]

  /// A file that git must read to compare, because its time changed, and the attributes that send it to the filter.
  private static let filtered: @Sendable (String, String) throws -> Void = { checkout, _ in
    try "README filter=dep diff=dep\n".write(
      toFile: "\(checkout)/.git/info/attributes", atomically: true, encoding: .utf8)
    try touch("\(checkout)/README")
  }

  private static let edited: @Sendable (String, String) throws -> Void = { checkout, mark in
    try filtered(checkout, mark)
    try "edited".write(toFile: "\(checkout)/README", atomically: true, encoding: .utf8)
  }

  private static func touch(_ path: String) throws {
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: path)
  }

  private static func hook(_ folder: String, _ mark: String) throws {
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try "#!/bin/sh\n\(mark)\n".write(toFile: "\(folder)/post-index-change", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(folder)/post-index-change")
  }

  /// The trap of a setting in the repository's own config.
  private static func setting(
    _ name: String, _ command: [String] = status, after: @escaping @Sendable (String, String) throws -> Void = filtered
  ) -> GitTrap {
    GitTrap(testDescription: name, command: command) { checkout, mark in
      try after(checkout, mark)
      try git(checkout, "config", name, mark)
    }
  }

  static let all = [
    setting("filter.dep.clean"), setting("filter.dep.process"),
    setting("diff.external", ["diff"], after: edited), setting("diff.dep.command", ["diff"], after: edited),
    setting("diff.dep.textconv", ["diff"], after: edited),
    GitTrap(testDescription: "alias", command: ["mine"]) { try git($0, "config", "alias.mine", "!\($1)") },
    GitTrap(testDescription: "core.hooksPath", command: status) { checkout, mark in
      try filtered(checkout, mark)
      try hook("\(checkout)/.git/mine", mark)
      try git(checkout, "config", "core.hooksPath", "\(checkout)/.git/mine")
    },
    GitTrap(testDescription: "include.path", command: status) { checkout, mark in
      try git(checkout, "config", "--file", ".git/more", "core.fsmonitor", mark)
      try git(checkout, "config", "include.path", "more")
    },
    GitTrap(testDescription: "a config of the worktree", command: status) { checkout, mark in
      try git(checkout, "config", "extensions.worktreeConfig", "true")
      try git(checkout, "config", "--worktree", "core.fsmonitor", mark)
    },
    GitTrap(testDescription: "core.sshCommand", command: ["cat-file", "-p", "HEAD:README"]) { checkout, mark in
      try loseABlob(checkout)
      try git(checkout, "config", "core.sshCommand", mark)
    },
    GitTrap(testDescription: "an ext URL", command: ["cat-file", "-p", "HEAD:README"]) { checkout, mark in
      try loseABlob(checkout)
      try git(checkout, "config", "protocol.ext.allow", "always")
      try git(checkout, "config", "remote.origin.url", "ext::\(mark)")
    },
    // Each setting of these repositories is one that a clone can have.
    GitTrap(
      testDescription: "core.fsmonitor", command: status, set: { try git($0, "config", "core.fsmonitor", $1) },
      isRefused: false),
    GitTrap(
      testDescription: "a hook", command: status,
      set: { checkout, mark in
        try filtered(checkout, mark)
        try hook("\(checkout)/.git/hooks", mark)
      }, isRefused: false),
    GitTrap(
      testDescription: "a filter of the user", command: status, set: filtered,
      userConfig: { "[filter \"dep\"]\n  clean = \($0); cat\n  required = true\n" }, isRefused: false),
    GitTrap(
      testDescription: "a filter process of the user", command: status, set: filtered,
      userConfig: { "[filter \"dep\"]\n  process = \($0)\n" }, isRefused: false),
    GitTrap(
      testDescription: "a fetch of a lost object", command: ["cat-file", "-p", "HEAD:README"],
      set: { checkout, _ in try loseABlob(checkout) }, userConfig: { "[core]\n  sshCommand = \($0)\n" },
      isRefused: false),
  ]

  /// Makes the repository a partial clone that lacks a file's content, which git then fetches when it needs it.
  private static func loseABlob(_ checkout: String) throws {
    let blob = try git(checkout, "rev-parse", "HEAD:README")
    try FileManager.default.removeItem(atPath: "\(checkout)/.git/objects/\(blob.prefix(2))/\(blob.dropFirst(2))")
    try git(checkout, "config", "remote.origin.url", "ssh://git@example.invalid/dep.git")
    try git(checkout, "config", "remote.origin.promisor", "true")
    try git(checkout, "config", "remote.origin.partialclonefilter", "blob:none")
  }
}

@discardableResult
private func git(_ folder: String, _ args: String...) throws -> String {
  let identity = ["-c", "user.email=t@example.com", "-c", "user.name=t", "-c", "commit.gpgsign=false"]
  let r = try runCommand("/usr/bin/git", ["-C", folder] + identity + args)
  try #require(r.status == 0, Comment(rawValue: "git \(args.joined(separator: " ")): \(r.stderr)"))
  return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// This Mac with another user config for git.
private struct UserConfigMachine: WrappingMachine {
  let base: any Machine
  let config: String

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    let env = (env ?? ProcessInfo.processInfo.environment).merging(["GIT_CONFIG_GLOBAL": config]) { $1 }
    return try base.run(executable, args, env: env, input: input, timeout: timeout)
  }
}

@Suite struct UntrustedGitTests {
  private final class Bench {
    let home: Home
    let service: Service
    let checkout: String
    let marker: String
    let site: any SessionSite

    init(_ trap: GitTrap) throws {
      home = Home(path: try makeShortTempFolder())
      let config: JSON = [
        "claude": "/usr/bin/false", "tmux": "/usr/bin/true", "github": ["pollSeconds": 0], "depot": ["enabled": false],
      ]
      try config.text.write(toFile: home.config, atomically: true, encoding: .utf8)
      service = try Service(home: home, sbPath: "/usr/bin/true")
      checkout = "\(home.path)/checkout"
      marker = "\(home.path)/marker"
      let mark = "\(home.path)/mark"
      try "#!/bin/sh\n: >'\(marker)'\n".write(toFile: mark, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mark)
      let userConfig = "\(home.path)/user-config"
      try trap.userConfig(mark).write(toFile: userConfig, atomically: true, encoding: .utf8)
      site = CheckedSite(service.mac, machine: UserConfigMachine(base: service.mac.machine, config: userConfig))
      try FileManager.default.createDirectory(atPath: checkout, withIntermediateDirectories: false)
      try git(checkout, "init", "-q", "-b", "main")
      try "readme".write(toFile: "\(checkout)/README", atomically: true, encoding: .utf8)
      try git(checkout, "add", ".")
      try git(checkout, "commit", "-qm", "first")
      try git(checkout, "remote", "add", "origin", "https://github.com/acme/dep.git")
      try git(checkout, "update-ref", "refs/remotes/origin/main", "main")
      try trap.set(checkout, mark)
    }

    deinit { try? FileManager.default.removeItem(atPath: home.path) }

    var isSprung: Bool { FileManager.default.fileExists(atPath: marker) }

    /// Each entry of the git folder with its bytes and its time.
    func gitFolder() throws -> [String: String] {
      let folder = "\(checkout)/.git"
      var entries: [String: String] = [:]
      for path in try FileManager.default.subpathsOfDirectory(atPath: folder) {
        let attributes = try FileManager.default.attributesOfItem(atPath: "\(folder)/\(path)")
        let time = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let bytes = FileManager.default.contents(atPath: "\(folder)/\(path)")?.base64EncodedString() ?? ""
        entries[path] = "\(time) \(bytes)"
      }
      return entries
    }
  }

  /// The control for the tests below: the trap works.
  @Test(arguments: GitTrap.all)
  func plainGitRunsTheCommandThatARepositoryNames(_ trap: GitTrap) throws {
    let b = try Bench(trap)

    _ = try b.service.runGit(b.checkout, trap.command, at: b.site)

    #expect(b.isSprung)
  }

  @Test(arguments: GitTrap.all)
  func untrustedGitRunsNothingAndWritesNothing(_ trap: GitTrap) throws {
    let b = try Bench(trap)
    let before = try b.gitFolder()

    let site = try? b.service.untrustedGit(b.checkout, at: b.site).site
    #expect((site == nil) == trap.isRefused)
    if let site {
      for command in GitTrap.all.map(\.command) { _ = try b.service.runGit(b.checkout, command, at: site) }
    }

    #expect(!b.isSprung)
    #expect(try b.gitFolder() == before)
  }

  /// The whole check that a reclaim and a removal make of a checkout.
  @Test(arguments: GitTrap.all)
  func theCheckOfACheckoutRunsNothingAndWritesNothing(_ trap: GitTrap) throws {
    let b = try Bench(trap)
    let before = try b.gitFolder()

    _ = b.service.checkoutHoldsWork(b.checkout)
    _ = try? b.service.requireUntouchedCheckout(b.checkout, movedFrom: b.checkout, to: b.checkout)
    _ = try? b.service.requireUntouchedMirror("\(b.checkout)/.git", movedFrom: b.checkout, to: b.checkout)

    #expect(!b.isSprung)
    #expect(try b.gitFolder() == before)
  }

  /// git doesn't enter a submodule, whose own config names the command.
  @Test func aFilterOfASubmoduleDoesNotRun() throws {
    let trap = try #require(GitTrap.all.first)
    let b = try Bench(trap)
    let parent = "\(b.home.path)/parent"
    try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: false)
    try git(parent, "init", "-q", "-b", "main")
    try FileManager.default.moveItem(atPath: b.checkout, toPath: "\(parent)/sub")
    try git(parent, "-c", "core.fsmonitor=false", "add", "sub")
    try git(parent, "commit", "-qm", "sub")
    try git(parent, "update-ref", "refs/remotes/origin/main", "main")
    try? FileManager.default.removeItem(atPath: b.marker)

    #expect(!b.service.checkoutHoldsWork(parent))

    #expect(!b.isSprung)
    _ = try b.service.runGit(parent, ["status", "--porcelain"], at: b.site)
    #expect(b.isSprung, "plain git no longer enters the submodule")
  }

  /// These settings name a command that no check of sbd reaches today, or another place to look for one.
  @Test(arguments: [
    "gpg.program", "gpg.ssh.program", "credential.helper", "core.editor", "core.pager", "core.askPass", "core.gitProxy",
    "core.attributesFile", "core.worktree", "include.path", "includeIf.gitdir:/.path", "url.ext::x.insteadOf",
    "remote.origin.uploadpack", "remote.origin.vcs", "merge.dep.driver", "hook.mine.command", "submodule.dep.update",
    "extensions.worktreeConfig", "user.email",
  ])
  func aCheckoutWithASettingThatNoCloneWritesHoldsWork(_ name: String) throws {
    let b = try Bench(GitTrap(testDescription: "", command: []) { _, _ in })
    try #require(!b.service.checkoutHoldsWork(b.checkout))
    try git(b.checkout, "config", name, name == "core.worktree" ? b.checkout : "x")

    #expect(b.service.checkoutHoldsWork(b.checkout) == (name != "core.worktree"))
  }

  /// The setting makes git compare another folder than the one that sbd deletes.
  @Test func aCheckoutWhoseConfigNamesAnotherFolderHoldsWork() throws {
    let b = try Bench(GitTrap(testDescription: "", command: []) { _, _ in })
    let other = "\(b.home.path)/other"
    try FileManager.default.copyItem(atPath: b.checkout, toPath: other)
    try git(b.checkout, "config", "core.worktree", other)
    try "work".write(toFile: "\(b.checkout)/README", atomically: true, encoding: .utf8)

    #expect(b.service.checkoutHoldsWork(b.checkout))
  }
}
