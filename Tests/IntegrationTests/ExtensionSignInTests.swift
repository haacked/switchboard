import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// The browser sign-in of an extension, from `sb ext signin` and the requests behind it, against `FakeMCP`,
/// `FakeOAuth`, `FakeKeychain`, and `BrowserStub`.
@Suite(.blocking(timeLimit: .seconds(120))) struct ExtensionSignInTests {
  private static let id = ExtensionBench.id
  private static let command = "sb ext signin \(id)"

  private func header(_ request: HTTPMessage) -> String { request.headers["authorization"] ?? "" }

  /// Expects an extension that needs a sign-in, and no Keychain item of it.
  private func expectNoSignIn(_ b: ExtensionBench, _ when: String, sourceLocation: SourceLocation = #_sourceLocation)
    throws
  {
    #expect(b.accounts.isEmpty, "\(when)", sourceLocation: sourceLocation)
    #expect(try b.state() == .needsSignIn, "\(when)", sourceLocation: sourceLocation)
  }

  // MARK: Signing in

  @Test func aSignInGivesTheItemsAndOutlivesSbd() throws {
    let b = try ExtensionBench(signIn: true)

    #expect(try b.add(b.withSignIn()).state == .needsSignIn)
    #expect(try b.sources().first?.state == .needsSignIn)
    #expect(try b.progress() == SignInProgress(signedIn: false, waiting: false))
    let before = try b.sbd.sb("ext")
    #expect(before.contains(Self.command) && before.contains("sign-in: not signed in"), "\(before)")
    #expect(b.fake.requests.isEmpty && b.oauth.requests.isEmpty)

    let r = try b.runSignIn("--json")
    try #require(r.status == 0, "\(text(r))")
    let url = try #require(b.browser.calls.first)
    #expect(try decode(ExtensionInfo.self, r.stdout).state == .ready)
    #expect(r.stderr.contains(url), "\(text(r))")
    #expect(try b.progress() == SignInProgress(signedIn: true, waiting: false))
    #expect(try b.sbd.sb("ext").contains("sign-in: signed in"))

    let list = try b.list("--refresh")
    #expect(list.error == nil)
    #expect(list.items.count == 2)
    let token = try #require(b.oauth.accessTokens.first)
    let calls = b.fake.requests.filter { $0.body?["method"] == "tools/call" }
    #expect(!calls.isEmpty && calls.allSatisfy { header($0) == "Bearer \(token)" })

    b.sbd.stopSbd()
    try b.sbd.startSbd()
    #expect(try b.list("--refresh").error == nil)
    #expect(try b.state() == .ready)
    #expect(b.browser.calls.count == 1)
    #expect(b.oauth.registrations.count == 1 && b.oauth.codeGrants.count == 1)
  }

  /// Only the time limit ends this sign-in, because the user never comes back from the browser.
  @Test func aSignInThatTakesTooLongFailsWithTheReason() throws {
    let b = try ExtensionBench(signIn: true, signInSeconds: 1)
    try b.browser.become(.idle)
    try b.add(b.withSignIn())

    let r = try b.runSignIn()

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stdout.contains(try #require(b.browser.calls.first)), "\(text(r))")
    #expect(r.stderr.contains("time limit"), "\(text(r))")
    #expect(try b.progress()?.error?.contains("time limit") == true)
    try expectNoSignIn(b, "after the time limit")
  }

  @Test func aSignInThatIsNotAllowedSendsNothingAndOpensNoBrowser() throws {
    let b = try ExtensionBench()
    func expectRefused(_ why: String, naming text: String = "") {
      let error = failure(b.sbd, "extension-signin", ["id": .string(Self.id)])
      #expect(error != "no error" && !error.contains("unknown request"), "\(why): \(error)")
      #expect(text.isEmpty || error.contains(text), "\(why): \(error)")
    }

    expectRefused("not installed", naming: "no extension")
    try b.add(b.withSignIn(), approve: false)
    expectRefused("not approved", naming: "approv")
    try b.add(b.withSignIn())
    _ = try b.ext(["off", Self.id])
    expectRefused("off")
    _ = try b.ext(["on", Self.id])
    try b.add(b.withKey)
    expectRefused("an API key")
    try b.add()
    expectRefused("no sign-in")

    #expect(b.browser.calls.isEmpty)
    #expect(b.fake.requests.isEmpty && b.oauth.requests.isEmpty)
  }

  @Test func withoutASignInNothingReachesTheServer() throws {
    let b = try ExtensionBench(besideApp: true, signIn: true)
    try b.add(b.withSignIn())
    let item: [String: JSON] = ["source": .string(Self.id), "id": "T-1"]

    var errors = [try b.list().error ?? "ok", try b.list("--refresh").error ?? "ok"]
    for (op, args) in [
      ("item", item), ("items-start", item), ("items-do", item.merging(["action": "close"]) { $1 }),
    ] { errors.append(try b.sbd.appFailure(op, args)) }

    for error in errors {
      #expect(error.contains("needs you to sign in") && error.contains(Self.command), "\(error)")
    }
    #expect(b.fake.requests.isEmpty && b.oauth.requests.isEmpty)
    #expect(try ls(b.sbd).isEmpty)
  }

  /// Another sign-in can belong to another person, whose items differ.
  @Test func aNewSignInDropsTheItemsOfTheOldOne() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()
    #expect(try b.list("--refresh").items.count == 2)
    b.fake.answer("tools/call", .http(status: 503, body: "busy"))

    try b.signIn()

    #expect(try b.list().items.isEmpty)
    #expect(b.record?.accessToken == b.oauth.accessTokens.last)
  }

  @Test func anUnreadableKeychainSendsNothingAndLosesNoSignIn() throws {
    let b = try ExtensionBench(besideApp: true, signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()
    let good = try b.list("--refresh")
    b.sbd.stopSbd()
    b.keychain.failReads()
    try b.sbd.startSbd()
    let sent = (b.fake.requests.count, b.oauth.requests.count)

    let list = try b.list("--refresh")
    #expect(list.items == good.items && list.error?.contains("Keychain") == true, "\(list.error ?? "")")
    let item: [String: JSON] = ["source": .string(Self.id), "id": "T-1"]
    #expect(try b.sbd.appFailure("item", item).contains("Keychain"))
    #expect(try b.sbd.appFailure("items-do", item.merging(["action": "close"]) { $1 }).contains("Keychain"))
    guard case .failed? = try b.state() else {
      Issue.record("not failed")
      return
    }
    #expect((b.fake.requests.count, b.oauth.requests.count) == sent)

    b.keychain.recover()
    #expect(try b.list("--refresh").error == nil)
    #expect(try b.state() == .ready)
    #expect(b.oauth.codeGrants.count == 1)
  }

  /// The server can know the first person by a cookie, whatever the token says.
  @Test func noRequestCarriesACookieOfAnEarlierAnswer() throws {
    let b = try ExtensionBench(signIn: true)
    b.fake.setCookie("sbtest-person=first; Path=/; Max-Age=3600")
    try b.add(b.withSignIn())
    try b.signIn()
    #expect(try b.list("--refresh").error == nil)
    try b.sbd.sb("ext", "signout", Self.id)
    let sent = b.fake.requests.count

    try b.signIn()
    #expect(try b.list("--refresh").items.count == 2)

    #expect(b.fake.requests.dropFirst(sent).contains { $0.body?["method"] == "tools/call" })
    #expect((b.fake.requests + b.oauth.requests).allSatisfy { $0.headers["cookie"] == nil })
  }

  // MARK: Several hosts

  /// A server whose sign-in page is on another port than its other endpoints, and whose callback names no issuer.
  private func benchThatAsks() throws -> ExtensionBench {
    let b = try ExtensionBench(signIn: true)
    b.oauth.promisesIssuer = false
    b.oauth.sendsIssuer = false
    try b.oauth.movePage()
    try b.add(b.withSignIn())
    return b
  }

  /// Expects that the sign-in server got no request but for its metadata, and that no browser opened.
  private func expectNothingSent(
    _ b: ExtensionBench, _ when: String, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let sent = b.oauth.requests.map(\.route).filter { !$0.hasPrefix("/.well-known/") }
    #expect(sent.isEmpty, "\(when)", sourceLocation: sourceLocation)
    #expect(b.browser.calls.isEmpty, "\(when)", sourceLocation: sourceLocation)
  }

  /// The text with one space for each run of white space, because `sb` breaks lines at the width of a terminal.
  private func unwrapped(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

  /// Whether the text names the server and each host with what it is for.
  private func names(_ asked: ApprovedSignIn, in text: String) -> Bool {
    let text = unwrapped(text)
    return text.contains(asked.server)
      && asked.uses.allSatisfy { text.contains(unwrapped("\($0.host): \($0.purpose)")) }
  }

  private func questions(in r: CommandResult) -> Int { r.stdout.components(separatedBy: "[y/N]").count - 1 }

  private func signInOnTerminal(_ b: ExtensionBench, _ flags: String..., answer: String) throws -> CommandResult {
    try GroupTests().onTerminal(b.sbd, ["ext", "signin", Self.id] + flags, answer: answer)
  }

  @Test func onlyAYesOnATerminalAnswersTheQuestionAboutTheHosts() throws {
    let b = try benchThatAsks()
    try #require(b.oauth.pageOrigin != b.oauth.origin)
    func expectUnanswered(_ r: CommandResult, _ when: String) throws {
      #expect(r.status == 1, "\(when): \(text(r))")
      expectNothingSent(b, when)
      try expectNoSignIn(b, when)
      #expect(try b.progress() == SignInProgress(signedIn: false, waiting: false), "\(when)")
      #expect(try b.approvedSignIn() == nil, "\(when)")
    }

    let command = ["ext", "signin", Self.id]
    let yes = Data("y\n".utf8)
    let withoutTerminal = [
      ("a pipe", try b.sbd.run(command, input: yes, timeout: 60)),
      ("a pipe and --json", try b.sbd.run(command + ["--json"], input: yes, timeout: 60)),
    ]
    for (when, r) in withoutTerminal {
      try expectUnanswered(r, when)
      #expect(names(b.asked, in: r.stderr), "\(when): \(text(r))")
      #expect(unwrapped(r.stderr).contains("Run \(Self.command) in a terminal"), "\(when): \(text(r))")
      #expect(!r.stderr.contains("--yes") && questions(in: r) == 0, "\(when): \(text(r))")
    }
    let json = try signInOnTerminal(b, "--json", answer: "y")
    try expectUnanswered(json, "a terminal and --json")
    #expect(names(b.asked, in: json.stdout) && questions(in: json) == 0, "\(text(json))")

    for answer in ["n", ""] {
      let r = try signInOnTerminal(b, answer: answer)
      try expectUnanswered(r, "the answer '\(answer)'")
      #expect(names(b.asked, in: r.stdout) && questions(in: r) == 1, "\(text(r))")
    }

    let flag = try b.runSignIn("--yes")
    try expectUnanswered(flag, "--yes")
    #expect(flag.stderr.contains("doesn't take --yes"), "\(text(flag))")
  }

  @Test func aYesSignsInAndIsRemembered() throws {
    let b = try benchThatAsks()

    let r = try signInOnTerminal(b, answer: "y")

    try #require(r.status == 0 && questions(in: r) == 1, "\(text(r))\n\(b.log)")
    #expect(b.browser.calls.first?.hasPrefix("\(b.oauth.pageOrigin)/authorize?") == true)
    #expect(try b.list("--refresh").items.count == 2)
    #expect(b.record?.hostsPassed == true)
    let approved = b.asked
    #expect(try b.approvedSignIn() == approved)

    // Before any restart, so sbd still has the entry that it held in memory at the yes.
    _ = try b.ext(["off", Self.id])
    _ = try b.ext(["on", Self.id])
    #expect(try b.approvedSignIn() == approved)
    try b.signIn()
    try b.sbd.sb("ext", "signout", Self.id)
    try b.signIn()

    b.sbd.stopSbd()
    try b.sbd.startSbd()
    b.oauth.revokeAccess()
    #expect(try b.list("--refresh").error == nil)
    #expect(b.oauth.refreshes.count == 1)
    #expect(b.record?.hostsPassed == true)
    b.sbd.stopSbd()
    try b.sbd.startSbd()
    #expect(try b.list("--refresh").error == nil)
    try b.signIn()
    #expect(try b.approvedSignIn() == approved)
  }

  @Test func aYesCountsOnlyForItsServerItsHostsAndItsInstall() throws {
    let b = try benchThatAsks()
    let other = try FakeMCP()
    other.requireSignIn(at: b.oauth)
    let (asked, hosts) = (b.asked, b.oauth.hosts)
    func finish(_ start: SignInStart) throws { _ = try b.waitForSignIn(start.attempt) }

    let swapped = SignInHosts(
      issuer: hosts.issuer, page: hosts.token, token: hosts.page, registration: hosts.registration)
    let partial = SignInHosts(issuer: hosts.issuer, page: hosts.page, token: hosts.token)
    for wrong in [swapped, partial] {
      let answer = ApprovedSignIn(server: asked.server, hosts: wrong)
      #expect(try b.beginSignIn(answer: answer) == .question(asked), "\(wrong)")
      #expect(try b.approvedSignIn() == nil, "\(wrong)")
    }
    expectNothingSent(b, "after answers about other hosts")
    try finish(b.startSignIn(answer: asked))

    try b.add(b.withSignIn(url: other.url.absoluteString))
    let elsewhere = ApprovedSignIn(server: other.url.absoluteString, hosts: hosts)
    #expect(try b.beginSignIn() == .question(elsewhere), "another server URL")
    try b.add(b.withSignIn())
    try finish(b.startSignIn())

    try b.sbd.sb("ext", "rm", Self.id)
    try b.add(b.withSignIn())
    #expect(try b.beginSignIn() == .question(asked), "a new install")
    try finish(b.startSignIn(answer: asked))

    try b.oauth.movePage()
    let moved = b.asked
    try #require(moved != asked)
    #expect(try b.beginSignIn() == .question(moved), "another page")
    #expect(try b.beginSignIn(answer: asked) == .question(moved), "a yes to the earlier page")
    #expect(try b.approvedSignIn() == asked)
    #expect(try b.progress() == SignInProgress(signedIn: true, waiting: false), "a question ends no sign-in")
    try finish(b.startSignIn(answer: moved))
    #expect(try b.approvedSignIn() == moved)
    #expect(b.browser.calls.count == 4)
  }

  /// Which server the extension has when the yes comes. The question came for the first server.
  enum ServerAtTheYes: String, Sendable { case first, second, secondAfterItsQuestion, firstAgain }
  /// `first` and `second` name the server of the yes or of the remembered yes. `otherHosts` is the current server
  /// with hosts that sbd doesn't ask about.
  enum Yes: String, Sendable { case none, first, second, otherHosts }

  struct YesRow: Sendable, CustomTestStringConvertible {
    let server: ServerAtTheYes
    let answer: Yes
    let remembered: Yes
    let starts: Bool
    var testDescription: String { "\(server.rawValue), yes \(answer.rawValue), remembered \(remembered.rawValue)" }
  }

  /// A yes counts only when it is the value that sbd works out for the server and the hosts at that time.
  @Test(
    arguments: [
      YesRow(server: .first, answer: .first, remembered: .none, starts: true),
      YesRow(server: .first, answer: .otherHosts, remembered: .none, starts: false),
      YesRow(server: .first, answer: .none, remembered: .none, starts: false),
      YesRow(server: .first, answer: .none, remembered: .first, starts: true),
      YesRow(server: .first, answer: .second, remembered: .none, starts: false),
      YesRow(server: .second, answer: .first, remembered: .none, starts: false),
      YesRow(server: .secondAfterItsQuestion, answer: .first, remembered: .none, starts: false),
      YesRow(server: .second, answer: .none, remembered: .first, starts: false),
      YesRow(server: .second, answer: .first, remembered: .first, starts: false),
      YesRow(server: .second, answer: .second, remembered: .first, starts: true),
      YesRow(server: .firstAgain, answer: .first, remembered: .none, starts: true),
      YesRow(server: .firstAgain, answer: .second, remembered: .none, starts: false),
      YesRow(server: .firstAgain, answer: .second, remembered: .first, starts: true),
      YesRow(server: .first, answer: .otherHosts, remembered: .first, starts: true),
    ])
  func aYesCountsOnlyForTheServerThatSbdAsksAbout(_ row: YesRow) throws {
    let b = try benchThatAsks()
    let other = try FakeMCP()
    other.requireSignIn(at: b.oauth)
    let first = b.asked
    let second = ApprovedSignIn(server: other.url.absoluteString, hosts: first.hosts)
    func use(_ server: ApprovedSignIn) throws { try b.add(b.withSignIn(url: server.server)) }
    if row.remembered != .none {
      let remembered = row.remembered == .first ? first : second
      try use(remembered)
      _ = try b.waitForSignIn(b.startSignIn(answer: remembered).attempt)
      try b.sbd.sb("ext", "signout", Self.id)
      try use(first)
    } else {
      #expect(try b.beginSignIn() == .question(first))
    }
    let before = try b.approvedSignIn()
    let (calls, sent) = (b.browser.calls.count, b.oauth.requests.count)
    let current: ApprovedSignIn
    switch row.server {
    case .first: current = first
    case .second, .secondAfterItsQuestion:
      try use(second)
      current = second
      if row.server == .secondAfterItsQuestion { #expect(try b.beginSignIn() == .question(second)) }
    case .firstAgain:
      try use(second)
      try use(first)
      current = first
    }
    let swapped = SignInHosts(
      issuer: first.hosts.issuer, page: first.hosts.token, token: first.hosts.page,
      registration: first.hosts.registration)
    let answer: ApprovedSignIn? =
      switch row.answer {
      case .none: nil
      case .first: first
      case .second: second
      case .otherHosts: ApprovedSignIn(server: current.server, hosts: swapped)
      }

    let answered = try b.beginSignIn(answer: answer)

    if row.starts {
      guard case .started(let start) = answered else {
        Issue.record("sbd asked about \(answered)")
        return
      }
      _ = try b.waitForSignIn(start.attempt)
      #expect(try b.approvedSignIn() == current)
    } else {
      #expect(answered == .question(current))
      #expect(try b.approvedSignIn() == before)
      #expect(b.browser.calls.count == calls)
      let routes = b.oauth.requests.dropFirst(sent).map(\.route).filter { !$0.hasPrefix("/.well-known/") }
      #expect(routes.isEmpty, "\(routes)")
    }
  }

  /// The feeder types y only once the question is in the file that the pipe fills, and n when it never comes.
  @Test func theQuestionShowsThroughAPipeBeforeSbReadsTheAnswer() throws {
    let b = try benchThatAsks()
    let shown = "\(b.sbd.home.path)/shown"
    FileManager.default.createFile(atPath: shown, contents: nil)
    let feeder = """
      i=0; while [ $i -lt 100 ] && ! grep -q 'y/N' "$SHOWN"; do sleep 0.1; i=$((i+1)); done
      if grep -q 'y/N' "$SHOWN"; then echo y; else echo n; fi; sleep 3
      """
    let command = ["/bin/sh", "-c", #""$@" | tee "$SHOWN""#, "sh", "\(Instance.bin)/sb", "ext", "signin", Self.id]

    let r = try runCommand(
      "/bin/sh", ["-c", "( \(feeder) ) | /usr/bin/script \"$@\"", "sh"] + scriptArguments(command),
      env: b.sbd.environment(["SHOWN": shown]), timeout: 60)

    let piped = (try? String(contentsOfFile: shown, encoding: .utf8)) ?? ""
    #expect(names(b.asked, in: piped), "\(piped)\n\(text(r))")
    #expect(try b.approvedSignIn() == b.asked, "\(piped)\n\(text(r))")
  }

  /// The output is open only for reading, so it takes no question. The shell then reads the line that `sb` left on the
  /// terminal.
  @Test(arguments: ["y", "n"]) func anOutputThatTakesNoQuestionGetsNoAnswer(_ answer: String) throws {
    let b = try benchThatAsks()

    let r = try GroupTests().onTerminal(
      b.sbd, ["ext", "signin", Self.id], answer: answer,
      shell: #""$@" 1</dev/null; status=$?; IFS= read -r line; echo "left=[$line]"; exit $status"#)

    #expect(r.status != 0, "\(text(r))")
    #expect(unwrapped(r.stdout).contains("so sb read no answer"), "\(text(r))")
    #expect(r.stdout.contains("left=[\(answer)]"), "\(text(r))")
    expectNothingSent(b, "the answer \(answer)")
    #expect(try b.approvedSignIn() == nil)
    #expect(try b.progress() == SignInProgress(signedIn: false, waiting: false))
  }

  /// The metadata changes right after the answer that the first question comes from.
  @Test func hostsThatChangeBeforeTheYesGiveASecondQuestion() throws {
    let b = try benchThatAsks()

    for (answers, status) in [("y\nn", Int32(1)), ("y\ny", 0)] {
      let first = b.asked
      try b.oauth.movePageAfterNextMetadata()
      let r = try signInOnTerminal(b, answer: answers)
      let second = b.asked
      try #require(first != second)

      #expect(r.status == status && questions(in: r) == 2, "\(text(r))")
      #expect(names(first, in: r.stdout) && names(second, in: r.stdout), "\(text(r))")
      if status == 0 {
        #expect(b.browser.calls.map { $0.hasPrefix("\(second.hosts.page)/authorize?") } == [true])
        #expect(b.oauth.registrations.count == 1 && b.oauth.codeGrants.count == 1)
        #expect(try b.approvedSignIn() == b.asked)
        #expect(try b.state() == .ready)
      } else {
        expectNothingSent(b, "after a yes and a no")
        #expect(try b.approvedSignIn() == nil)
      }
    }
  }

  @Test func aYesThatSbdCanNotSaveSendsNothing() throws {
    let b = try benchThatAsks()
    let asked = b.asked

    try b.withUnsavableConfig {
      #expect(throws: (any Error).self) { try b.beginSignIn(answer: asked) }
    }

    expectNothingSent(b, "after the save failed")
    try expectNoSignIn(b, "after the save failed")
    #expect(try b.beginSignIn() == .question(asked), "sbd kept the yes in memory")
    expectNothingSent(b, "after the second question")
  }

  @Test func aCallbackThatMustNameTheIssuerNeedsNoQuestion() throws {
    let b = try ExtensionBench(signIn: true)
    try b.oauth.movePage()
    try b.add(b.withSignIn())

    try b.signIn()

    #expect(b.browser.calls.first?.hasPrefix("\(b.oauth.pageOrigin)/authorize?") == true)
    #expect(try b.list("--refresh").items.count == 2)
    #expect(b.record?.hostsPassed == true)
    #expect(try b.approvedSignIn() == nil)

    b.oauth.sendsIssuer = false
    #expect(try b.runSignIn().status == 1)
    #expect(b.oauth.codeGrants.count == 1, "a callback without the promised iss")
    b.oauth.promisesIssuer = false
    #expect(try b.beginSignIn() == .question(b.asked))
  }

  /// The second round has the same record with the mark, so only the missing mark stops the first one.
  @Test func aRecordWithoutTheMarkRenewsAtNoOtherHost() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignInAndOneView)
    try b.signIn()
    var record = try #require(b.record)
    #expect(record.hostsPassed == nil)
    try b.oauth.movePage()
    record.tokenEndpoint = "\(b.oauth.pageOrigin)/token"
    record.expiresAtMs = 1
    record.renewAtMs = 1
    let sent = (b.fake.requests.count, b.oauth.requests.count)

    for passed in [nil, true] as [Bool?] {
      record.hostsPassed = passed
      b.sbd.stopSbd()
      try b.store(record)
      try b.sbd.startSbd()
      let list = try b.list("--refresh")

      if passed == nil {
        #expect(list.error?.contains(Self.command) == true, "\(list.error ?? "no error")")
        #expect(try b.state() == .needsSignIn)
        #expect((b.fake.requests.count, b.oauth.requests.count) == sent)
      } else {
        #expect(list.error == nil && list.items.count == 2, "\(list.error ?? "")")
        #expect(b.oauth.refreshes == [record.refreshToken ?? ""])
        #expect(b.record?.hostsPassed == true)
      }
    }
  }

  // MARK: The right server

  /// Each redirect comes with a sign-in that works, so only its refusal keeps the token here.
  @Test func aRedirectTakesNoTokenAndNoCodeElsewhere() throws {
    let b = try ExtensionBench(signIn: true)
    let other = try FakeMCP()
    try b.add(b.withSignInAndOneView)
    try b.signIn()

    for target in [other.url.absoluteString, "\(b.fake.origin)/elsewhere"] {
      b.fake.answer("tools/call", .http(status: 307, headers: ["Location": target]))
      #expect(try b.list("--refresh").error?.contains("redirect") == true, "\(target)")
    }
    b.fake.answer("tools/call", nil)

    b.oauth.tokenAnswer = .http(status: 307, headers: ["Location": other.url.absoluteString])
    b.oauth.revokeAccess()
    #expect(try b.list("--refresh").error?.contains("redirect") == true)
    #expect(b.oauth.refreshes.count == 1)
    #expect(b.record?.refreshToken == b.oauth.refreshTokens.first, "a redirect ends no sign-in")
    let again = try b.runSignIn()
    #expect(again.status == 1 && again.stderr.contains("redirect"), "\(text(again))")
    #expect(b.oauth.codeGrants.count == 2)

    #expect(other.requests.isEmpty)
    #expect(!b.fake.requests.contains { $0.route == "/elsewhere" })
  }

  @Test func aManifestThatMovesAndAnExtensionThatComesBackNeedANewSignIn() throws {
    let b = try ExtensionBench(signIn: true)
    let other = try FakeMCP()
    try b.add(b.withSignIn())
    try b.signIn()

    #expect(try b.add(b.withSignIn(url: other.url.absoluteString)).approved)
    try expectNoSignIn(b, "on another origin")
    #expect(try b.list("--refresh").error?.contains(Self.command) == true)
    #expect(other.requests.isEmpty)
    try b.add(b.withSignIn())
    try expectNoSignIn(b, "back on the first origin")

    try b.signIn()
    try b.add(b.withSignIn(url: "\(b.fake.origin)/mcp2"))
    try expectNoSignIn(b, "on another path")
    _ = try b.list("--refresh")
    #expect(!b.fake.requests.contains { $0.route == "/mcp2" })

    try b.add(b.withSignIn())
    try b.signIn()
    try b.sbd.sb("ext", "rm", Self.id)
    try b.add(b.withSignIn())
    try expectNoSignIn(b, "after a removal")
    let sent = b.fake.requests.count
    _ = try b.list("--refresh")
    #expect(b.fake.requests.count == sent)
  }

  // MARK: Expiry and 401

  /// Each list reads two views at once. The fake takes a refresh token once, so a second refresh would end the sign-in.
  @Test func twoViewsAtOnceRefreshOnceForEachTokenThatEnds() throws {
    let b = try ExtensionBench(signIn: true)
    b.oauth.expiresIn = 1
    try b.add(b.withSignIn())
    try b.signIn()
    b.oauth.expiresIn = 3600
    let renewAtMs = try #require(b.record?.renewAtMs)
    try b.sbd.waitFor("the token's renewal time") { nowMs() > renewAtMs }

    #expect(try b.list("--refresh").error == nil)
    #expect(try b.list("--view", "all").error == nil)
    #expect(b.oauth.refreshes == [b.oauth.refreshTokens[0]])
    #expect(b.fake.requests.filter { $0.body?["method"] == "tools/call" }.count == 2)
    #expect(!b.fake.requests.contains { header($0).hasSuffix(b.oauth.accessTokens[0]) }, "it had expired")

    for round in 2...3 {
      // The new token ends long before its expiry, so only a 401 tells sbd.
      b.oauth.revokeAccess()
      #expect(try b.list("--refresh").error == nil, "round \(round)")
      #expect(b.oauth.refreshes == Array(b.oauth.refreshTokens.prefix(round)), "round \(round)")
    }
    #expect(try b.state() == .ready)
    #expect(b.record?.refreshToken == b.oauth.refreshTokens.last)
  }

  @Test func aReadIsSentOnceMoreAfterARefusedTokenAndThenTheSignInEnds() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignInAndOneView)
    try b.signIn()

    b.fake.answerNext("tools/call", FakeMCP.badToken)
    let list = try b.list("--refresh")
    #expect(list.items.count == 2 && list.error == nil, "\(list.error ?? "")")
    #expect(b.calls("list_tickets").count == 2)
    #expect(b.oauth.refreshes.count == 1)

    b.fake.answerNext("tools/call", FakeMCP.badToken)
    try b.sbd.sb("items", "show", Self.id, "T-1")
    #expect(b.calls("read_ticket").count == 2)
    #expect(b.oauth.refreshes.count == 2)

    b.fake.refusesEveryToken = true
    #expect(try b.list("--refresh").error != nil)
    #expect(b.oauth.refreshes.count == 3)
    try expectNoSignIn(b, "after the server refused a new token")
    #expect(try b.progress()?.error != nil)
    let sent = (b.fake.requests.count, b.oauth.requests.count)
    _ = try b.list("--refresh")
    _ = try b.list()
    #expect((b.fake.requests.count, b.oauth.requests.count) == sent)
  }

  /// sbd can't tell whether a server that answers 401 to `tools/call` ran the tool.
  @Test func anActionIsNeverSentTwice() throws {
    let b = try ExtensionBench(besideApp: true, signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()
    let close: [String: JSON] = ["source": .string(Self.id), "id": "T-1", "action": "close"]

    // The server refuses the token at `initialize`, before any tool call.
    b.oauth.revokeAccess()
    #expect(try b.sbd.appCall("items-do", close) == ["closed": "T-1"])
    #expect(b.calls("close_ticket").count == 1)
    #expect(b.oauth.refreshes.count == 1)

    b.fake.answerNext("tools/call", FakeMCP.badToken)
    let error = try b.sbd.appFailure("items-do", close)
    #expect(error.contains("try again"), "\(error)")
    #expect(b.calls("close_ticket").count == 2)
    #expect(b.oauth.refreshes.count == 2)

    #expect(try b.sbd.appCall("items-do", close) == ["closed": "T-1"])
    #expect(b.calls("close_ticket").count == 3)
    #expect(b.oauth.refreshes.count == 2)
  }

  @Test func aBusySignInServerKeepsTheSignInAndARevokedOneEndsIt() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()
    let good = try b.list("--refresh")
    #expect(good.items.count == 2)

    b.oauth.revokeAccess()
    b.oauth.tokenAnswer = .http(status: 503, body: "busy")
    let busy = try b.list("--refresh")
    #expect(busy.items == good.items)
    #expect(busy.error?.contains("503") == true && busy.error?.contains(Self.command) == true, "\(busy.error ?? "")")
    #expect(try b.state() == .ready)
    #expect(b.record != nil)

    b.oauth.tokenAnswer = nil
    b.oauth.revokeEverything()
    #expect(try b.list("--refresh").error?.contains(Self.command) == true)
    try expectNoSignIn(b, "after invalid_grant")
    #expect(try b.progress()?.error?.contains("invalid_grant") == true)

    try b.signIn()
    #expect(try b.list("--refresh").items.count == 2)
  }

  // MARK: Ending a sign-in

  /// Each step ends a sign-in whose browser is still open. The user then finishes it in the browser.
  @Test func aSignInThatEndedWhileTheBrowserWaitedStoresNothing() throws {
    let b = try ExtensionBench(signIn: true)
    try b.browser.become(.idle)
    let lapsed = b.withSignIn().merging(["actions": []]) { $1 }
    try b.add(b.withSignIn())
    let steps: [(name: String, end: () throws -> Void, restore: () throws -> Void)] = [
      ("cancel", { _ = try b.sbd.client.call("extension-signin-cancel", ["id": .string(Self.id)]) }, {}),
      ("signout", { try b.sbd.sb("ext", "signout", Self.id) }, {}),
      ("off", { _ = try b.ext(["off", Self.id]) }, { _ = try b.ext(["on", Self.id]) }),
      ("a lapsed approval", { try b.add(lapsed, approve: false) }, { try b.add(b.withSignIn()) }),
      ("rm", { try b.sbd.sb("ext", "rm", Self.id) }, { try b.add(b.withSignIn()) }),
    ]

    for step in steps {
      let start = try b.startSignIn()
      #expect(start.opened)
      #expect(try b.progress() == SignInProgress(signedIn: false, waiting: true), "\(step.name)")
      let waiter = Outcome.detached { try b.waitForSignIn(start.attempt) }

      try step.end()

      #expect(try !BrowserStub.visit(start.url), "\(step.name): the callback still answered")
      try #require(waiter.done.wait(timeout: .now() + 30) == .success, "\(step.name): the wait went on")
      #expect(throws: (any Error).self, "\(step.name)") { try waiter.result?.get() }
      if step.name == "rm" {
        #expect(try b.infos().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: b.folder))
      } else {
        #expect(try b.progress()?.waiting == false, "\(step.name)")
      }
      try step.restore()
      try expectNoSignIn(b, step.name)
    }
    #expect(b.browser.calls.count == steps.count)
    #expect(b.oauth.codeGrants.isEmpty)
    #expect(b.keychain.written.isEmpty)
  }

  @Test func aNewVersionOfTheManifestKeepsTheSignInThatWaits() throws {
    let b = try ExtensionBench(signIn: true)
    try b.browser.become(.idle)
    try b.add(b.withSignIn())
    let start = try b.startSignIn()

    try b.add(b.withSignIn().merging(["version": "1.1.0"]) { $1 })

    #expect(try b.progress()?.waiting == true)
    #expect(try BrowserStub.visit(start.url))
    _ = try b.waitForSignIn(start.attempt)
    #expect(try b.state() == .ready)
    #expect(try b.list("--refresh").items.count == 2)
  }

  @Test func aRestartOfSbdEndsTheSignInThatWaits() throws {
    let b = try ExtensionBench(signIn: true)
    try b.browser.become(.idle)
    try b.add(b.withSignIn())
    let start = try b.startSignIn()
    let waiter = Outcome.detached { try b.waitForSignIn(start.attempt) }

    b.sbd.stopSbd()
    try b.sbd.startSbd()

    try #require(waiter.done.wait(timeout: .now() + 30) == .success)
    #expect(throws: (any Error).self) { try waiter.result?.get() }
    #expect(throws: (any Error).self) { try b.waitForSignIn(start.attempt) }
    #expect(try !BrowserStub.visit(start.url))
    #expect(try b.progress() == SignInProgress(signedIn: false, waiting: false))
    try b.browser.become(.loggingIn)
    try b.signIn()
    #expect(try b.state() == .ready)
  }

  enum Ending: String, CaseIterable { case rm, signout, move }

  /// The server holds the tokens of a refresh and of a second sign-in, so the ending waits for the refresh.
  @Test(arguments: Ending.allCases)
  func anEndingWaitsForARefreshAndNoReadWaitsForTheEnding(_ ending: Ending) throws {
    let b = try ExtensionBench(signIn: true)
    let other = try FakeMCP()
    try b.add(b.withSignInAndOneView)
    try b.signIn()
    try b.browser.become(.idle)
    let start = try b.startSignIn()
    b.oauth.revokeAccess()
    b.oauth.holdTokens()
    defer { b.oauth.releaseTokens() }
    let read = Outcome.detached { try b.list("--refresh") }
    try b.sbd.waitFor("the refresh") { b.oauth.refreshes.count == 1 }
    #expect(try BrowserStub.visit(start.url))
    try b.sbd.waitFor("the exchange") { b.oauth.codeGrants.count == 2 }

    let end = Outcome.detached {
      switch ending {
      case .rm: try b.sbd.sb("ext", "rm", Self.id)
      case .signout: try b.sbd.sb("ext", "signout", Self.id)
      case .move: _ = try b.add(b.withSignIn(url: other.url.absoluteString))
      }
    }
    #expect(throws: (any Error).self) { try b.waitForSignIn(start.attempt) }
    #expect(try b.infos().count == 1)
    #expect(try b.sources().count == 1)
    _ = try b.list()
    _ = try b.sbd.client.call("extension-signin-cancel", ["id": .string(Self.id)])
    #expect(b.oauth.tokenAnswers == 1 && end.result == nil, "the reads waited for the ending")

    b.oauth.releaseTokens()
    for done in [end.done, read.done] { try #require(done.wait(timeout: .now() + 30) == .success) }
    try end.result?.get()
    try b.sbd.waitFor("the late tokens") { b.oauth.tokenAnswers == 3 }
    #expect(b.accounts.isEmpty)
    if ending == .rm {
      #expect(try b.infos().isEmpty)
      #expect(!FileManager.default.fileExists(atPath: b.folder))
    } else {
      try expectNoSignIn(b, ending.rawValue)
      #expect(!FileManager.default.fileExists(atPath: b.itemsFile))
    }
    #expect(other.requests.isEmpty)
    #expect(b.accounts.isEmpty, "a late write")
  }

  /// A refresh that ends after the change must reach the source that the change made.
  @Test func aChangeThatKeepsTheSignInDoesNotWaitForARefresh() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignInAndOneView)
    try b.signIn()
    b.oauth.revokeAccess()
    b.oauth.holdTokens()
    defer { b.oauth.releaseTokens() }
    let read = Outcome.detached { try b.list("--refresh") }
    try b.sbd.waitFor("the refresh") { b.oauth.refreshes.count == 1 }

    _ = try b.ext(["off", Self.id])
    _ = try b.ext(["on", Self.id])
    try b.add(b.withSignInAndOneView.merging(["version": "1.1.0"]) { $1 })
    #expect(b.oauth.tokenAnswers == 1, "a change waited for the refresh")

    b.oauth.releaseTokens()
    try #require(read.done.wait(timeout: .now() + 30) == .success)
    #expect(try b.list("--refresh").error == nil)
    #expect(b.oauth.refreshes.count == 1)
    #expect(b.record?.refreshToken == b.oauth.refreshTokens.last)
    #expect(try b.state() == .ready)
  }

  /// The token endpoint holds the second person's tokens until after the cancel.
  @Test func aCancelDuringTheExchangeKeepsTheEarlierSignInAndItsItems() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()
    let good = try b.list("--refresh")
    let record = try #require(b.record)
    let items = try Data(contentsOf: URL(fileURLWithPath: b.itemsFile))
    b.oauth.holdTokens()
    defer { b.oauth.releaseTokens() }
    let start = try b.startSignIn()
    try b.sbd.waitFor("the exchange") { b.oauth.codeGrants.count == 2 }

    _ = try b.sbd.client.call("extension-signin-cancel", ["id": .string(Self.id)])
    #expect(throws: (any Error).self) { try b.waitForSignIn(start.attempt) }
    b.oauth.releaseTokens()
    try b.sbd.waitFor("the late tokens") { b.oauth.tokenAnswers == 2 }

    #expect(b.oauth.accessTokens.count == 2)
    // sbd says nothing when it drops the tokens, so several requests give it the time to misuse them.
    for _ in 0..<5 {
      #expect(try b.progress() == SignInProgress(signedIn: true, waiting: false))
      #expect(b.record == record)
      #expect(try Data(contentsOf: URL(fileURLWithPath: b.itemsFile)) == items)
    }
    #expect(try b.list().items == good.items)
    #expect(try b.list("--refresh").error == nil)
    #expect(!b.fake.requests.contains { header($0).hasSuffix(b.oauth.accessTokens[1]) })
  }

  @Test func aSignOutAndARemovalLeaveNoTokenAndNoItems() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()
    _ = try b.list("--refresh")

    b.keychain.failDeletes()
    #expect(try b.sbd.run("ext", "signout", Self.id).status != 0)
    #expect(try b.list("--refresh").error == nil, "a sign-out that failed keeps the sign-in")
    #expect(try b.sbd.run("ext", "rm", Self.id).status != 0)
    #expect(try b.infos().count == 1 && b.accounts.count == 1, "a removal that failed keeps the extension")
    b.keychain.recover()
    #expect(FileManager.default.fileExists(atPath: b.itemsFile))

    let out = try b.sbd.sb("ext", "signout", Self.id)
    #expect(out.contains("Signed out on this Mac. The server can still list the sign-in."), "\(out)")
    try expectNoSignIn(b, "after the sign-out")
    #expect(!FileManager.default.fileExists(atPath: b.itemsFile))
    let sent = b.fake.requests.count
    #expect(try b.list("--refresh").items.isEmpty)
    #expect(b.fake.requests.count == sent)

    try b.signIn()
    _ = try b.list("--refresh")
    #expect(FileManager.default.fileExists(atPath: b.itemsFile))
    #expect(try b.sbd.sb("ext", "rm", Self.id).contains("its sign-in"))
    #expect(b.accounts.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: b.folder))
  }

  /// The Keychain keeps the first person's sign-in, because sbd could neither replace nor delete it. A new
  /// `callbackPort` changes neither the server nor the client, so that sign-in would still fit the manifest.
  @Test(arguments: [true, false])
  func aSignInThatSbdCouldNotReplaceDoesNotComeBack(_ keychainRecovers: Bool) throws {
    let b = try ExtensionBench(signIn: true)
    b.oauth.allow(client: "switchboard-desktop")
    func manifest() throws -> [String: JSON] {
      let port = try #require(LocalPort.free())
      return b.withSignIn(client: ["clientId": "switchboard-desktop", "callbackPort": .number(Double(port))])
    }
    try b.add(manifest())
    try b.signIn()
    b.keychain.failWrites()
    b.keychain.failDeletes()
    try b.signIn()
    try #require(b.record?.accessToken == b.oauth.accessTokens.first)
    #expect(b.oauth.registrations.isEmpty)
    // A read of the items here would save the second sign-in.
    if keychainRecovers { b.keychain.recover() }

    try b.write(b.manifest(manifest()))
    let added = try b.sbd.run(["ext", "add", b.file, "--yes"], timeout: 60)

    let sent = b.fake.requests.count
    if keychainRecovers {
      #expect(added.status == 0, "\(text(added))")
      try expectNoSignIn(b, "after the new port")
      b.sbd.stopSbd()
      try b.sbd.startSbd()
    }
    let list = try b.list("--refresh")
    if !keychainRecovers {
      #expect(added.status != 0, "\(text(added))")
      #expect(list.error == nil, "the old manifest and the second sign-in stay")
      #expect(b.fake.requests.dropFirst(sent).contains { header($0).hasSuffix(b.oauth.accessTokens[1]) })
    }
    #expect(!b.fake.requests.dropFirst(sent).contains { header($0).hasSuffix(b.oauth.accessTokens[0]) })
    #expect(!b.oauth.refreshes.contains(b.oauth.refreshTokens[0]))
    if keychainRecovers { try expectNoSignIn(b, "after a restart") }
  }

  @Test(arguments: ["off", "not approved"])
  func aSignOutWorksWhileTheExtensionCanNotRun(_ why: String) throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()
    if why == "off" {
      _ = try b.ext(["off", Self.id])
    } else {
      let asksForMore = b.withSignIn().merging(["sessionMcp": true]) { $1 }
      try #require(try !b.add(asksForMore, approve: false).approved)
    }
    try #require(b.accounts.count == 1)

    try b.sbd.sb("ext", "signout", Self.id)

    #expect(b.accounts.isEmpty)
  }

  /// `sb ext add` deletes the sign-in before it writes the new manifest, and here nothing did.
  @Test func aManifestThatMovesInTheFolderEndsTheSignIn() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()

    try b.manifest(b.withSignIn(url: "\(b.fake.origin)/mcp2")).text
      .write(toFile: "\(b.folder)/manifest.json", atomically: true, encoding: .utf8)
    _ = try b.ext(["on", Self.id])

    #expect(b.accounts.isEmpty)
    #expect(try b.progress()?.signedIn == false)
  }

  // MARK: Another kind of sign-in

  @Test func anotherKindOfSignInGetsNoTokenOfTheOldOne() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()

    b.fake.requireSignIn(at: nil)
    var sent = b.fake.requests.count
    try b.add()
    #expect(b.accounts.isEmpty)
    #expect(try b.list("--refresh").items.count == 2)
    #expect(b.fake.requests.dropFirst(sent).allSatisfy { header($0).isEmpty })

    b.fake.requireSignIn(at: b.oauth)
    try b.add(b.withSignIn())
    try b.signIn()
    b.fake.requireSignIn(at: nil)
    sent = b.fake.requests.count
    #expect(try b.add(b.withKey).state == .needsSettings)
    #expect(b.accounts.isEmpty)
    #expect(try b.list("--refresh").error?.contains("settings") == true)
    #expect(b.fake.requests.count == sent)
    let set = try b.setKey()
    try #require(set.status == 0, "\(text(set))")
    #expect(try b.list("--refresh").items.count == 2)
    #expect(b.fake.requests.dropFirst(sent).allSatisfy { header($0) == "Bearer \(ExtensionBench.key)" })
  }

  @Test func theRemovalOfADamagedExtensionDeletesItsSignIn() throws {
    let b = try ExtensionBench(signIn: true)
    try b.add(b.withSignIn())
    try b.signIn()
    b.sbd.stopSbd()
    try "{".write(toFile: "\(b.folder)/manifest.json", atomically: true, encoding: .utf8)
    try b.sbd.startSbd()
    try #require(b.accounts.count == 1)

    #expect(try b.sbd.sb("ext", "rm", Self.id).contains("its sign-in"))

    #expect(b.accounts.isEmpty)
    #expect(try b.infos().isEmpty)
  }

  // MARK: Who may ask

  /// `sb` in a session's pane with the variables that mark it unset, and each request as raw JSON on sbd's socket.
  @Test func aSessionCanNotSignInOrOutOrEndASignIn() throws {
    let b = try ExtensionBench(besideApp: true, signIn: true)
    try b.add(b.withSignIn())
    try b.browser.become(.idle)
    let start = try b.startSignIn()
    let s = try decode(SessionSummary.self, b.sbd.sb("new", b.sbd.work, "--name", "work", "--json"))
    try b.sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
    let ops = ["extension-signin", "extension-signin-wait", "extension-signin-cancel", "extension-signout"]
    let args: [String: JSON] = ["id": .string(Self.id), "attempt": .string(start.attempt)]
    let answer = args.merging(["answer": try JSON(encoding: b.asked)]) { $1 }
    let requests: [(op: String, args: [String: JSON])] = ops.map { ($0, args) } + [("extension-signin", answer)]
    let raw = requests.map { op, args in
      "printf '%s\\n' \(shellQuote(Instance.requestLine(op, args))) | \(ncCommand(to: b.sbd.home.socket));"
    }
    let commands = ["signin", "signout"].map {
      "env -u CLAUDECODE -u SB_SESSION_ID \(shellQuote("\(Instance.bin)/sb")) ext \($0) \(Self.id) 2>&1; echo \"status $?\";"
    }
    try b.sbd.writeScript("signin", "{ \((raw + commands).joined(separator: " ")) }")

    try b.sbd.appCall("send", ["session": .string(s.id), "text": "run signin"])
    let r = try b.sbd.scriptResult("signin", timeout: 60)

    #expect(r.stdout.components(separatedBy: "a session can't").count == raw.count + commands.count + 1, "\(text(r))")
    #expect(!r.stdout.contains("status 0") && !r.stdout.contains(#""ok":true"#), "\(text(r))")
    #expect(b.browser.calls == [start.url])
    #expect(try b.progress()?.waiting == true)
    #expect(try BrowserStub.visit(start.url), "the user's own sign-in still works")
    _ = try b.waitForSignIn(start.attempt)
    #expect(try b.state() == .ready)
  }

  // MARK: Text

  /// The tracker puts the access token in an item, and the token endpoint repeats each form that it gets.
  @Test func noOutputHoldsAToken() throws {
    let b = try ExtensionBench(signIn: true)
    b.fake.add("list_tickets") { [oauth = b.oauth] _ in
      ["tickets": [ExtensionBench.row("T-1", "has \(oauth.accessTokens.last ?? "")")]]
    }
    try b.add(b.withSignIn())

    b.oauth.tokenAnswer = .echo(status: 400)
    let failed = try b.runSignIn()
    #expect(failed.status == 1 && failed.stderr.contains("[key]"), "\(text(failed))")
    b.oauth.tokenAnswer = nil
    let signedIn = [try b.runSignIn(), try b.runSignIn("--json")]
    #expect(signedIn.allSatisfy { $0.status == 0 }, "\(signedIn.map(text))")
    #expect(try b.list("--refresh").items.map(\.title) == ["has [key]"])
    b.oauth.tokenAnswer = .echo(status: 503)
    b.oauth.revokeAccess()
    let error = try b.list("--refresh").error ?? ""
    #expect(error.contains("503") && error.contains("[key]"), "\(error)")

    var outputs = ([failed] + signedIn).flatMap { [$0.stdout, $0.stderr] } + b.keychain.calls
    outputs += try [
      b.sbd.sb("ext"), b.sbd.sb("ext", "--json"), b.sbd.sb("items", "--json"), b.sbd.sb("items", Self.id, "--json"),
    ]
    for path in [b.sbd.home.config, b.sbd.home.log, b.itemsFile, "\(b.folder)/manifest.json"] {
      outputs.append(try String(contentsOfFile: path, encoding: .utf8))
    }
    let secrets = b.oauth.secrets
    // Three codes with their verifiers, and two sign-ins with two tokens each.
    try #require(Set(secrets).count == 10)
    for output in outputs {
      #expect(!secrets.contains { output.contains($0) }, "\(output)")
    }
  }

  /// A session or a host can read what the app reads, and `state` would let it answer the callback.
  @Test func whileTheBrowserWaitsNothingShowsTheSignInPage() throws {
    let b = try ExtensionBench(signIn: true)
    try b.browser.become(.idle)
    try b.add(b.withSignIn())
    let start = try b.startSignIn()
    let query = URLComponents(string: start.url)?.queryItems
    let state = try #require(query?.first { $0.name == "state" }?.value)
    #expect(b.browser.calls == [start.url])

    let sources = try b.sbd.sb("items", "--json")
    let outputs = [sources, try b.sbd.sb("ext", "--json"), try b.sbd.sb("ext"), b.log]

    #expect(JSON.parse(sources)?.array?.first?["signIn"]?["waiting"] == true, "\(sources)")
    for output in outputs { #expect(!output.contains(state) && !output.contains("/authorize?"), "\(output)") }
    // The page still works, so `state` was the one that counts.
    #expect(try BrowserStub.visit(start.url))
    _ = try b.waitForSignIn(start.attempt)
    #expect(try b.state() == .ready)
  }
}
