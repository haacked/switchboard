import Foundation
import SwitchboardCore
import Testing

/// A public key that the box's git signs with and the box's agent lists.
let boxSigningKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHN3aXRjaGJvYXJkLXRlc3Qta2V5LW9ubHk tester@box"

extension Instance {
  func commit(_ dir: String, _ file: String) throws {
    try "x".write(toFile: "\(dir)/\(file)", atomically: true, encoding: .utf8)
    try git(dir, "add", file)
    try git(dir, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-q", "-m", file)
  }

  @discardableResult
  func poll(all: Bool = false) throws -> JSON {
    try client.call("poll", ["all": .bool(all)])
  }

  /// A sbd with the shared hogli host on the box, where every check passes once the automatic setup ran: the
  /// connection carries a Claude token, the box's git signs with a key that the box's agent lists, and a login shell
  /// on the box finds the box's bin first. An empty `token` stands for a connection without one.
  static func healthyBox(
    box: JSON? = Instance.coderWorkspace("running"), host extra: [String: JSON] = [:], token: String = "test-token",
    startingSbd: Bool = true
  ) throws -> Instance {
    let sbd = try Instance.remoteHogli(box: box, host: extra, boxBin: true, startingSbd: false)
    sbd.sbdEnvironment["CLAUDE_CODE_OAUTH_TOKEN"] = token
    let path = "PATH='\(sbd.boxBin)':\"$PATH\"\nexport PATH\n"
    for profile in [".profile", ".zprofile"] {
      try path.write(toFile: "\(sbd.boxHome)/\(profile)", atomically: true, encoding: .utf8)
    }
    try "[user]\n\tsigningkey = \(boxSigningKey)\n[gpg]\n\tformat = ssh\n".write(
      toFile: "\(sbd.boxHome)/.gitconfig", atomically: true, encoding: .utf8)
    try sbd.writeBoxProgram(
      "ssh-add",
      """
      #!/bin/sh
      [ "$1" = -L ] || exit 2
      echo '\(boxSigningKey)'

      """)
    if startingSbd { try sbd.startSbd() }
    return sbd
  }
}

extension FakeGitHub {
  func checks(_ number: Int, _ state: String) {
    change(number) { $0["commits"] = ["nodes": [["commit": ["statusCheckRollup": ["state": .string(state)]]]]] }
  }
}

/// Gives the PR the state, with the folder's tip as its head commit.
func setPRAtTip(
  _ github: FakeGitHub, _ sbd: Instance, _ cwd: String, number: Int = 122953, state: String = "MERGED"
) throws {
  let tip = try sbd.git(cwd, "rev-parse", "HEAD")
  github.change(number) {
    $0["state"] = .string(state)
    $0["headRefOid"] = .string(tip)
  }
}

/// A remote session in a worktree on the branch of PR 122953, after a commit. GitHub reports the PR in `state`
/// with that commit as its head, and the poller has read it. With `shortHostWait`, a request waits 2 s for
/// the link.
func finishedOnBox(_ github: FakeGitHub, state: String = "MERGED", shortHostWait: Bool = false) throws
  -> (Instance, Instance.BoxSession, String)
{
  let wait = shortHostWait ? Instance.shortHostWait : [:]
  let sbd = try Instance.remoteForRemoval(
    host: Instance.listsPostHog, config: Instance.gitHubConfig(github).merging(wait) { $1 })
  if shortHostWait { try sbd.connectHost() }
  let (_, origin) = try sbd.makeBoxRepoWithOrigin()
  let s = try sbd.startBoxWorktree(branch: Instance.mergedBranch)
  try sbd.commit(s.cwd, "a.txt")
  try setPRAtTip(github, sbd, s.cwd, state: state)
  try sbd.poll(all: true)
  try sbd.waitFor(s.id, "the PR's state") { $0.pr?.number == 122953 && $0.pr?.state.rawValue == state }
  return (sbd, s, origin)
}
