import Foundation
import SwitchboardCore
import Testing

private let refusal = "ssh: connect to host mini.local port 22: Operation timed out"

/// A project folder that no cwd names. A transcript there is found only by a search of its account's project folders.
private let elsewhere = "-somewhere-else"

private func assistantLine(_ text: String) -> String {
  JSON.object([
    "type": "assistant", "message": ["role": "assistant", "content": [["type": "text", "text": .string(text)]]],
  ])
  .text
}

private func prLinkLine(_ repo: String, _ number: Int) -> String {
  #"{"type":"pr-link","prNumber":\#(number),"prRepository":"\#(repo)"}"#
}

extension Instance {
  /// The path of the conversation's transcript in the account's project folder that no cwd names.
  fileprivate func asideTranscript(_ account: String, _ claudeSessionId: String) -> String {
    "\(account)/projects/\(elsewhere)/\(claudeSessionId).jsonl"
  }

  /// Moves the transcript at `path` to the project folder that no cwd names in the same account, and returns its new
  /// path. The session's SessionStart named the old path, so a reader has to search the account for the new one.
  @discardableResult
  fileprivate func moveAside(_ path: String) throws -> String {
    let projects = ((path as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
    let moved = "\(projects)/\(elsewhere)/\((path as NSString).lastPathComponent)"
    try FileManager.default.createDirectory(
      atPath: (moved as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try FileManager.default.moveItem(atPath: path, toPath: moved)
    return moved
  }

  /// Appends the lines to the file at `path`, which this creates with its folder when it is missing.
  fileprivate func append(_ path: String, _ lines: String...) throws {
    let data = Data(lines.map { $0 + "\n" }.joined().utf8)
    guard let handle = FileHandle(forWritingAtPath: path) else {
      try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      try data.write(to: URL(fileURLWithPath: path))
      return
    }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
    try handle.close()
  }

  /// A session in the work folder that has answered its first prompt. It runs under the account `account` names, or
  /// under the account that sbd inherits when `account` is nil.
  fileprivate func answered(account: String?) throws -> SessionSummary {
    let named = account.map { ["--account", $0] } ?? []
    let s = try JSONCoding.decode(
      SessionSummary.self, from: try sb(["new", "--json", "--prompt", "hello"] + named + [work]))
    return try waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
  }

  /// A session on mini in `~/sb-box-repo`, a folder outside git, that has answered its first prompt. The stub
  /// wrote its transcript under the box's `~/.claude`.
  fileprivate func answeredOnBox() throws -> SessionSummary {
    try makeBoxFolder()
    let id = try self.id(of: try newOnHost("~/sb-box-repo", "--prompt", "hello"))
    let s = try waitFor(id, "the first reply on the box", timeout: 30) { $0.lastReply == "Done: hello" }
    try waitFor("the transcript on the box") { !boxTranscripts(s.claudeSessionId).isEmpty }
    return s
  }

  fileprivate func reply(_ id: String) throws -> JSON {
    try #require(JSON.parse(try sb("reply", "--json", id)))
  }

  /// Makes sbd run claude through a wrapper that sets `CLAUDE_CONFIG_DIR` to `account`, as a shell profile can. The
  /// pane still sets the session's own account. The wrapper keeps the stub's name, because sbd finds a live claude
  /// by its program's name.
  fileprivate func runClaude(inAccount account: String) throws {
    let folder = "\(home.path)/wrapper"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let wrapper = "\(folder)/claude-stub"
    try "#!/bin/sh\nCLAUDE_CONFIG_DIR='\(account)' exec '\(Instance.stub)' \"$@\"\n".write(
      toFile: wrapper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper)
    try set("claude", to: .string(wrapper))
  }
}

/// Which account's transcript sbd reads for a session: the GitHub poller's PR link, and `sb reply`. A local session
/// reads the account of the transcript that SessionStart named, else the account that its pane sets. A session on a
/// host reads `~/.claude` on the host. Each test moves
/// the transcript out of the path that SessionStart named, so only the account lookup can find it. It also writes a
/// decoy transcript of the same conversation in another account, which the lookup must not read.
@Suite(.blocking(timeLimit: .seconds(180))) struct TranscriptAccountTests {
  // MARK: The GitHub poller's PR link

  /// `account` nil runs the session under the account that sbd inherits, and the decoy is in account B. "B" runs it
  /// under account B, and the decoy is in the inherited account.
  @Test(arguments: [nil, "B"] as [String?])
  func thePollerLinksThePRThatTheTranscriptInTheSessionsAccountNames(account: String?) throws {
    let github = try FakeGitHub()
    let sbd = try Instance(accounts: ["B"], config: Instance.gitHubConfig(github))
    let s = try sbd.answered(account: account)
    let own = try #require(s.account)
    let other = try #require(account == nil ? sbd.account("B") : sbd.inheritedAccount)
    #expect(own != other)
    try sbd.moveAside(try #require(Transcript.find(s.claudeSessionId, account: own, cwd: s.cwd)))
    try sbd.append(sbd.asideTranscript(own, s.claudeSessionId), prLinkLine("haacked/review-code", 189))
    try sbd.append(sbd.asideTranscript(other, s.claudeSessionId), prLinkLine("PostHog/charts", 18303))

    try sbd.poll()

    let linked = try sbd.waitFor(s.id, "the PR that the transcript links") { $0.pr != nil }
    #expect(linked.pr?.repo == "haacked/review-code")
    #expect(linked.pr?.number == 189)
  }

  /// A wrapper runs claude under account B while the pane sets the inherited account. SessionStart names B's
  /// transcript, so the poller and `sb reply` search B, and the decoy in the inherited account stays unread.
  @Test func theReadsSearchTheAccountThatSessionStartNamedOverThePanesAccount() throws {
    let github = try FakeGitHub()
    let sbd = try Instance(accounts: ["B"], config: Instance.gitHubConfig(github), startingSbd: false)
    let b = sbd.account("B")
    try sbd.runClaude(inAccount: b)
    try sbd.startSbd()
    let s = try sbd.answered(account: nil)
    let pane = try #require(sbd.inheritedAccount)
    let moved = try sbd.moveAside(try #require(Transcript.find(s.claudeSessionId, account: b, cwd: s.cwd)))
    try sbd.append(moved, prLinkLine("haacked/review-code", 189), assistantLine("From B"))
    try sbd.append(
      sbd.asideTranscript(pane, s.claudeSessionId), prLinkLine("PostHog/charts", 18303), assistantLine("From the pane"))

    try sbd.poll()

    let linked = try sbd.waitFor(s.id, "the PR that B's transcript links") { $0.pr != nil }
    #expect(linked.pr?.repo == "haacked/review-code")
    #expect(linked.pr?.number == 189)
    let reply = try sbd.reply(s.id)
    #expect(reply["reply"]?.string == "From B", "\(reply)")
  }

  /// The box folder is outside git, so no branch lookup can find a PR. The decoy names a PR of a repo that the host
  /// may read, so a read of this Mac's account would link it.
  @Test func thePollerLinksThePRThatTheTranscriptOnTheHostNames() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.remote(host: Instance.listsPostHog, config: Instance.gitHubConfig(github))
    let s = try sbd.answeredOnBox()
    let moved = try sbd.moveAside(try #require(sbd.boxTranscripts(s.claudeSessionId).first))
    try sbd.append(moved, prLinkLine("PostHog/posthog", 122953))
    try sbd.append(
      sbd.asideTranscript(try #require(sbd.inheritedAccount), s.claudeSessionId), prLinkLine("PostHog/posthog", 122896))

    try sbd.poll(all: true)

    let linked = try sbd.waitFor(s.id, "the PR that the box's transcript links") { $0.pr != nil }
    #expect(linked.pr?.repo == "PostHog/posthog")
    #expect(linked.pr?.number == 122953)
  }

  // MARK: sb reply

  @Test(arguments: [nil, "B"] as [String?])
  func replyReadsTheTranscriptInTheSessionsAccount(account: String?) throws {
    let sbd = try Instance(accounts: ["B"])
    let s = try sbd.answered(account: account)
    let own = try #require(s.account)
    let other = try #require(account == nil ? sbd.account("B") : sbd.inheritedAccount)
    let moved = try sbd.moveAside(try #require(Transcript.find(s.claudeSessionId, account: own, cwd: s.cwd)))
    try sbd.append(moved, assistantLine("From the session's account"))
    try sbd.append(sbd.asideTranscript(other, s.claudeSessionId), assistantLine("From another account"))

    let reply = try sbd.reply(s.id)

    #expect(reply["reply"]?.string == "From the session's account", "\(reply)")
    #expect(reply["source"]?.string == "transcript", "\(reply)")
  }

  /// `aside` false leaves the transcript where SessionStart named it. True moves it to another project folder on the
  /// box, so sbd searches the box's `~/.claude`.
  @Test(arguments: [false, true])
  func replyOnAHostSessionReadsTheTranscriptOnTheHost(aside: Bool) throws {
    let sbd = try Instance.remote()
    let s = try sbd.answeredOnBox()
    let box = try #require(sbd.boxTranscripts(s.claudeSessionId).first)
    let transcript = aside ? try sbd.moveAside(box) : box
    try sbd.append(transcript, assistantLine("From the box"))
    try sbd.append(
      sbd.asideTranscript(try #require(sbd.inheritedAccount), s.claudeSessionId), assistantLine("From this Mac"))

    let reply = try sbd.reply(s.id)

    #expect(reply["reply"]?.string == "From the box", "\(reply)")
    #expect(reply["source"]?.string == "transcript", "\(reply)")
  }

  @Test func replyOnAHostSessionWithoutATranscriptOnTheHostIsTheStopHooksReply() throws {
    let sbd = try Instance.remote()
    let s = try sbd.answeredOnBox()
    for path in sbd.boxTranscripts(s.claudeSessionId) { try FileManager.default.removeItem(atPath: path) }
    try sbd.append(
      sbd.asideTranscript(try #require(sbd.inheritedAccount), s.claudeSessionId), assistantLine("From this Mac"))

    let reply = try sbd.reply(s.id)

    #expect(reply["reply"]?.string == "Done: hello", "\(reply)")
    #expect(reply["source"]?.string == "hook", "\(reply)")
  }

  /// With the link down, sbd can't read the host's transcript or its home, so it answers with the Stop hook's reply.
  @Test func replyOnAHostSessionWithTheLinkDownIsTheStopHooksReply() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    try sbd.connectHost()
    let s = try sbd.answeredOnBox()
    try sbd.dropLinkAndRefuse(refusal)

    let reply = try sbd.reply(s.id)

    #expect(reply["reply"]?.string == "Done: hello", "\(reply)")
    #expect(reply["source"]?.string == "hook", "\(reply)")
  }
}
