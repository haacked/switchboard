import Foundation
import SwitchboardCore
import Testing

extension CustomTestStringConvertible where Self: RawRepresentable, Self.RawValue == String {
  var testDescription: String { rawValue }
}

/// One case of a parameterized test, described by the name of the test it stands for.
struct Named<Value: Sendable>: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let value: Value

  init(_ name: String, _ value: Value) {
    testDescription = name
    self.value = value
  }
}

func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T { try JSONCoding.decode(type, from: text) }

extension Instance {
  /// The rows of `sb triage --json`.
  func triageJSON() throws -> [JSON] {
    try #require(JSON.parse(try sb("triage", "--json"))?.array)
  }
}

func decode(_ text: String) throws -> SessionSummary { try JSONCoding.decode(SessionSummary.self, from: text) }

/// Signs the program at `path` with an ad hoc signature. macOS kills a copy of a system program that keeps Apple's
/// signature, and a program that a test builds needs a signature for sbd to read its code.
func signAdHoc(_ path: String) throws {
  let signed = try runCommand("/usr/bin/codesign", ["--force", "-s", "-", path])
  guard signed.status == 0 else { throw TestError(description: "codesign failed: \(signed.stderr)") }
}

/// The environment of a command that Claude runs inside the session.
func inside(_ id: String) -> [String: String] { ["SB_SESSION_ID": id, "CLAUDECODE": "1"] }

func url(_ repo: String, _ number: Int) -> String { "https://github.com/\(repo)/pull/\(number)" }

/// A sbd with accounts A and B and A active, so new sessions run under A.
func instance(_ extra: [String: JSON] = [:]) throws -> Instance {
  let sbd = try Instance(accounts: ["A", "B"], inheriting: .unset, config: extra)
  try sbd.sb("account", "use", "A")
  return sbd
}

/// The additionalContext of each hook answer that the session's claude got, oldest first.
func contexts(_ sbd: Instance, _ s: SessionSummary) -> [String] {
  sbd.hookOutputs(s.claudeSessionId).compactMap { $0["hookSpecificOutput"]?["additionalContext"]?.string }
}

/// Starts a conversation with `sb manager new`.
func newConversation(_ sbd: Instance, name: String? = nil, _ text: String? = nil) throws -> SessionSummary {
  var args = ["manager", "new", "--json"]
  if let name { args += ["--name", name] }
  if let text { args.append(text) }
  return try decode(SessionSummary.self, sbd.sb(args))
}

/// Sends `text` to the session and waits for the turn's reply.
@discardableResult
func turn(_ sbd: Instance, _ id: String, _ text: String) throws -> SessionSummary {
  try sbd.sb("send", id, text)
  return try sbd.waitFor(id, "the reply to \(text)", timeout: 30) { $0.lastReply == "Done: \(text)" }
}

/// A conversation whose first turn, for `text`, has ended. It sends `text` with `sb send`, so only
/// `firstPromptStartsTheConversation` depends on the text that `sb manager new` takes.
func idleConversation(_ sbd: Instance, name: String? = nil, _ text: String = "hello") throws -> SessionSummary {
  let c = try newConversation(sbd, name: name)
  try sbd.waitFor(c.id, "the stub") { $0.live }
  return try turn(sbd, c.id, text)
}

func conversations(_ sbd: Instance) throws -> [SessionSummary] {
  try decode([SessionSummary].self, sbd.sb("manager", "ls", "--json"))
}

/// A work session that launched in the group and whose first turn ended.
func member(_ sbd: Instance, _ group: GroupSummary, name: String = "alpha") throws -> SessionSummary {
  let s = try sbd.client.call(
    "new", ["path": .string(sbd.work), "name": .string(name), "prompt": "hello", "group": .string(group.id)],
    as: SessionSummary.self)
  return try sbd.waitFor(s.id, "the first reply of \(name)", timeout: 30) { $0.lastReply == "Done: hello" }
}

/// A session on the branch of PostHog/charts#18303, whose PR the poller has read.
func chartsSession(_ sbd: Instance) throws -> SessionSummary {
  let s = try sbd.session(in: PollerWaitTests.charts, branch: PollerWaitTests.branch)
  try sbd.poll()
  return s
}

func session(_ sbd: Instance) throws -> SessionSummary {
  try sbd.session(in: DepotTests.posthog, branch: DepotTests.branch)
}

func new(_ sbd: Instance, _ path: String, _ name: String, branch: String? = nil) throws -> SessionSummary {
  var args: [String: JSON] = ["path": .string(path), "name": .string(name)]
  if let branch { args["branch"] = .string(branch) }
  return try sbd.client.call("new", args, as: SessionSummary.self)
}

/// A session whose first turn ended with an informational reply, so it needs you.
func needsYouSession(_ sbd: Instance, name: String = "t") throws -> SessionSummary {
  let s = try sbd.new(prompt: "hello", name: name)
  return try sbd.waitFor(s.id, "the summary of the first reply") {
    $0.state == .needsYou && $0.triage?.source == .summary
  }
}

func addGroup(_ sbd: Instance, _ name: String, _ sessions: String...) throws -> GroupSummary {
  try decode(GroupSummary.self, sbd.sb(["group", "add", "--json", name] + sessions))
}

/// Opens the group's chat, and creates it the first time.
func chat(_ sbd: Instance, _ group: String) throws -> SessionSummary {
  try decode(SessionSummary.self, sbd.sb("chat", group, "--json"))
}

/// Sends a turn to the group's chat, as a script does. It returns the whole JSON reply.
func send(_ sbd: Instance, _ group: String, _ text: String) throws -> JSON {
  try decode(JSON.self, sbd.sb("chat", group, "--send", text, "--json"))
}

/// The group's chat after its turn for `text` ended.
@discardableResult
func replied(
  _ sbd: Instance, _ group: String, _ text: String, sourceLocation: SourceLocation = #_sourceLocation
) throws -> SessionSummary {
  let id = try #require(try send(sbd, group, text)["id"]?.string, sourceLocation: sourceLocation)
  return try sbd.waitFor(id, "the reply to \(text)") { $0.lastReply == "Done: \(text)" }
}

func ls(_ sbd: Instance) throws -> [SessionSummary] { try decode([SessionSummary].self, sbd.sb("ls", "--json")) }

func chatFolder(_ sbd: Instance, _ group: GroupSummary) -> String { "\(sbd.home.path)/chats/\(group.id)" }

func triaged(_ sbd: Instance) throws -> [String] {
  try sbd.client.call("triage", as: [SessionSummary].self).map(\.id)
}

/// The text of each message that reached the session.
func sent(_ sbd: Instance, _ id: String) throws -> [String] {
  try sbd.events(id).filter { $0.kind == "sent" }.compactMap { $0.data["text"]?.string }
}

func requested(_ sbd: Instance, _ id: String) throws -> [Event] { try sbd.events(id, kind: "mcp_request") }

/// The last run of the stub claude for this session.
func lastLaunch(_ sbd: Instance, _ s: SessionSummary) -> Instance.StubCall? {
  sbd.stubCalls().last { $0.args.contains(s.claudeSessionId) }
}

/// Runs several ticks, so that every rule of the tick has seen the session.
func tick(_ sbd: Instance) throws {
  for _ in 0..<3 { try sbd.advanceClock(1_000) }
}

func kinds(_ sbd: Instance, _ id: String, after: Int64 = 0) throws -> [String] {
  try sbd.events(id).filter { $0.id > after }.map(\.kind)
}

func configText(_ sbd: Instance) throws -> String {
  try String(contentsOfFile: sbd.home.config, encoding: .utf8)
}

/// The strings of a JSON list.
func strings(_ value: JSON?) -> [String] { value?.array?.compactMap(\.string) ?? [] }

func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

func row(_ text: String) throws -> ScheduleRow { try JSONCoding.decode(ScheduleRow.self, from: text) }

func requests(_ github: FakeGitHub, _ method: String, to path: String) -> [FakeGitHub.RESTRequest] {
  github.restRequests(to: path).filter { $0.method == method }
}

func body(_ github: FakeGitHub, _ text: String) {
  github.change(122896) { $0["body"] = .string(text) }
}

/// The line's fields, with each run of spaces as one separator.
func fields(_ line: Substring) -> [String] {
  line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
}

func paneExists(_ t: Terminals, _ target: String) throws -> Bool {
  try runCommand(t.tmux, ["-S", t.socket, "has-session", "-t", "=\(target)"]).status == 0
}

/// Whether the process has exec'd sleep. Each process that a test starts opens its files and changes its folder
/// before that exec.
func runsSleep(_ pid: pid_t) -> Bool {
  guard let r = try? runCommand("/bin/ps", ["-o", "comm=", "-p", String(pid)]) else { return false }
  return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("sleep")
}

func suiteFile(_ type: String, _ tests: String...) -> String {
  "import Testing\n\nstruct \(type) {\n" + tests.map { "  @Test func \($0)() {}\n" }.joined() + "}\n"
}

/// The JSON that the command printed.
func parse(_ r: CommandResult, sourceLocation: SourceLocation = #_sourceLocation) throws -> JSON {
  try #require(
    JSON.parse(r.stdout), Comment(rawValue: "stdout: \(r.stdout)\nstderr: \(r.stderr)"), sourceLocation: sourceLocation)
}

/// Writes the file. It makes the folder first.
func write(_ text: String, to path: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try text.write(toFile: path, atomically: true, encoding: .utf8)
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

/// A worktree session on haacked/a whose removal holds at the trash check, after its folder moved to the trash.
func sessionInTheTrash(sourceLocation: SourceLocation = #_sourceLocation) throws -> (Instance, String, SessionSummary) {
  let sbd = try Instance()
  let repo = try sbd.repoWithOrigin()
  let a = try sbd.worktreeSession(repo, branch: "haacked/a")
  sbd.hold(holdTrashCheck)
  #expect(queued(try sbd.queueRemoval([a.id], scope: "work")) == [a.id], sourceLocation: sourceLocation)
  try sbd.waitForFolderInTrash(a)
  return (sbd, repo, a)
}

/// A box worktree on the merged branch whose repo pushes to haacked/elsewhere. Its transcript names
/// PostHog/posthog#122953, which merged at the worktree's tip, and sbd has read that PR. It gives the box's origin.
func mergedPRThatOnlyTheTranscriptNames(
  _ github: FakeGitHub, sourceLocation: SourceLocation = #_sourceLocation
) throws -> (Instance, Instance.BoxSession, String) {
  let sbd = try Instance.remoteForRemoval(host: Instance.listsPostHog, config: Instance.gitHubConfig(github))
  let (repo, origin) = try sbd.makeBoxRepoWithOrigin(url: "https://github.com/haacked/elsewhere.git")
  // A transcript's PR counts only in a repo that a remote names.
  try sbd.git(repo, "remote", "add", "mirror", "https://github.com/PostHog/posthog.git")
  let s = try sbd.startBoxWorktree(branch: Instance.mergedBranch)
  try sbd.commit(s.cwd, "a.txt")
  try setPRAtTip(github, sbd, s.cwd)
  let transcript = try #require(sbd.boxTranscripts(s.claudeSessionId).first, sourceLocation: sourceLocation)
  let handle = try #require(FileHandle(forWritingAtPath: transcript), sourceLocation: sourceLocation)
  handle.seekToEndOfFile()
  handle.write(Data((#"{"type":"pr-link","prNumber":122953,"prRepository":"PostHog/posthog"}"# + "\n").utf8))
  try handle.close()
  try sbd.poll(all: true)
  try sbd.waitFor(s.id, "the PR that the box's transcript names") { $0.pr?.number == 122953 }
  return (sbd, s, origin)
}
